"""MigrationRoom — Oracle source MCP server.

Read-only introspection and SELECT access to ONE Oracle database, exposed
over MCP/SSE so the migration agent can discover the source schema without
writing Python. Same shape as docker/databricks-mcp.

Two read-only layers: `sql_guard` refuses anything that is not a single
SELECT/WITH, and every statement runs inside `SET TRANSACTION READ ONLY`.

Environment:
    ORACLE_HOST       default "oracle"
    ORACLE_PORT       default 1521
    ORACLE_SERVICE    default "FREEPDB1"
    ORACLE_USER       default "tpch"
    ORACLE_PASSWORD   default "playground"
    MCP_PORT          default 8000
"""
from __future__ import annotations

import os
from contextlib import contextmanager
from typing import Any

import oracledb
from mcp.server.fastmcp import FastMCP
from mcp.server.transport_security import TransportSecuritySettings

from sql_guard import SqlNotAllowed, guard

# CLOBs (e.g. JSON documents) come back as str instead of LOB handles.
oracledb.defaults.fetch_lobs = False

# Host must be set at construction: FastMCP enables DNS-rebinding protection
# for its default 127.0.0.1 host, and LibreChat calls us as `oracle-mcp`
# (HTTP 421 otherwise). Keep the protection, allow the in-network names.
mcp = FastMCP(
    "oracle-source",
    host="0.0.0.0",
    port=int(os.environ.get("MCP_PORT", "8000")),
    transport_security=TransportSecuritySettings(
        allowed_hosts=["oracle-mcp:*", "localhost:*", "127.0.0.1:*"],
    ),
)


@contextmanager
def _cursor():
    """One short-lived connection per tool call — reconnecting is cheap and
    never leaves a stale handle in a long-lived SSE session."""
    conn = oracledb.connect(
        user=os.environ.get("ORACLE_USER", "tpch"),
        password=os.environ.get("ORACLE_PASSWORD", "playground"),
        host=os.environ.get("ORACLE_HOST", "oracle"),
        port=int(os.environ.get("ORACLE_PORT", "1521")),
        service_name=os.environ.get("ORACLE_SERVICE", "FREEPDB1"),
    )
    try:
        cur = conn.cursor()
        cur.execute("SET TRANSACTION READ ONLY")
        try:
            yield cur
        finally:
            cur.close()
            conn.rollback()
    finally:
        conn.close()


def _rows(cur) -> list[dict[str, Any]]:
    columns = [c[0].lower() for c in cur.description or []]
    return [dict(zip(columns, row)) for row in cur.fetchall()]


def _query(sql: str, binds: dict | None = None) -> list[dict[str, Any]]:
    with _cursor() as cur:
        cur.execute(sql, binds or {})
        return _rows(cur)


@mcp.tool()
def list_schemas() -> list[dict[str, Any]]:
    """List non-system schemas (users) that own at least one table, with
    table count. In Oracle a schema is the closest thing to a database."""
    return _query(
        "SELECT u.username AS schema_name, COUNT(t.table_name) AS table_count "
        "FROM all_users u JOIN all_tables t ON t.owner = u.username "
        "WHERE u.oracle_maintained = 'N' "
        "GROUP BY u.username ORDER BY u.username"
    )


@mcp.tool()
def list_tables(schema: str) -> list[dict[str, Any]]:
    """List tables in `schema` with optimizer row counts, size in bytes,
    partitioning, and table comments. `num_rows` comes from optimizer
    statistics (fresh after DBMS_STATS), `approx_bytes` from used blocks
    (8 KB blocks) — confirm with COUNT(*) when exact
    numbers matter. Materialized views appear here too (their container
    table); see `list_views` for the defining query."""
    return _query(
        "SELECT t.table_name, t.num_rows, t.partitioned, t.last_analyzed, "
        "       t.blocks * 8192 AS approx_bytes, "
        "       c.comments, "
        "       CASE WHEN m.mview_name IS NOT NULL THEN 'Y' ELSE 'N' END AS is_mview "
        "FROM all_tables t "
        "LEFT JOIN all_tab_comments c ON c.owner = t.owner AND c.table_name = t.table_name "
        "LEFT JOIN all_mviews m ON m.owner = t.owner AND m.mview_name = t.table_name "
        "WHERE t.owner = UPPER(:s) ORDER BY t.table_name",
        {"s": schema},
    )


@mcp.tool()
def list_views(schema: str) -> list[dict[str, Any]]:
    """List views and materialized views in `schema` with their defining SQL."""
    with _cursor() as cur:
        cur.execute(
            "SELECT 'MATERIALIZED VIEW' AS kind, mview_name AS name, refresh_mode, "
            "       refresh_method, query FROM all_mviews WHERE owner = UPPER(:s) "
            "ORDER BY mview_name",
            {"s": schema},
        )
        out = _rows(cur)
        cur.execute(
            "SELECT 'VIEW' AS kind, view_name AS name, text_vc AS query "
            "FROM all_views WHERE owner = UPPER(:s) ORDER BY view_name",
            {"s": schema},
        )
        return out + _rows(cur)


@mcp.tool()
def describe_table(schema: str, table: str) -> dict[str, Any]:
    """Full schema for one table: columns (type, precision/scale, nullability,
    default, virtual-column expression, comment), constraints (PK/FK/check —
    an `IS JSON` check marks a JSON column), indexes, and partitioning
    (type, key columns, interval, partition list). These are the
    Oracle-specific facts the type mapping has to decide on."""
    b = {"s": schema, "t": table}
    with _cursor() as cur:
        out: dict[str, Any] = {"table": f"{schema}.{table}".upper()}
        cur.execute(
            "SELECT c.column_name, c.data_type, c.data_length, c.char_length, "
            "       c.data_precision, c.data_scale, c.nullable, c.data_default, "
            "       c.virtual_column, cc.comments "
            "FROM all_tab_cols c "
            "LEFT JOIN all_col_comments cc ON cc.owner = c.owner "
            "  AND cc.table_name = c.table_name AND cc.column_name = c.column_name "
            "WHERE c.owner = UPPER(:s) AND c.table_name = UPPER(:t) AND c.hidden_column = 'NO' "
            "ORDER BY c.column_id",
            b,
        )
        out["columns"] = _rows(cur)
        cur.execute(
            "SELECT k.constraint_name, k.constraint_type, k.search_condition_vc AS condition, "
            "       (SELECT LISTAGG(col.column_name, ', ') WITHIN GROUP (ORDER BY col.position) "
            "          FROM all_cons_columns col "
            "         WHERE col.owner = k.owner AND col.constraint_name = k.constraint_name) AS columns, "
            "       r.table_name AS references_table "
            "FROM all_constraints k "
            "LEFT JOIN all_constraints r ON r.owner = k.r_owner AND r.constraint_name = k.r_constraint_name "
            "WHERE k.owner = UPPER(:s) AND k.table_name = UPPER(:t) "
            "  AND NOT (k.constraint_type = 'C' AND k.search_condition_vc LIKE '%IS NOT NULL') "
            "ORDER BY k.constraint_type, k.constraint_name",
            b,
        )
        out["constraints"] = _rows(cur)
        cur.execute(
            "SELECT i.index_name, i.index_type, i.uniqueness, i.partitioned, "
            "       LISTAGG(ic.column_name, ', ') WITHIN GROUP (ORDER BY ic.column_position) AS columns "
            "FROM all_indexes i JOIN all_ind_columns ic "
            "  ON ic.index_owner = i.owner AND ic.index_name = i.index_name "
            "WHERE i.table_owner = UPPER(:s) AND i.table_name = UPPER(:t) "
            "GROUP BY i.index_name, i.index_type, i.uniqueness, i.partitioned",
            b,
        )
        out["indexes"] = _rows(cur)
        cur.execute(
            "SELECT p.partitioning_type, p.subpartitioning_type, p.partition_count, p.interval, "
            "       (SELECT LISTAGG(k.column_name, ', ') WITHIN GROUP (ORDER BY k.column_position) "
            "          FROM all_part_key_columns k "
            "         WHERE k.owner = p.owner AND k.name = p.table_name AND k.object_type = 'TABLE') AS key_columns "
            "FROM all_part_tables p WHERE p.owner = UPPER(:s) AND p.table_name = UPPER(:t)",
            b,
        )
        part = _rows(cur)
        if part:
            cur.execute(
                "SELECT partition_name, high_value, num_rows FROM all_tab_partitions "
                "WHERE table_owner = UPPER(:s) AND table_name = UPPER(:t) "
                "ORDER BY partition_position",
                b,
            )
            part[0]["partitions"] = _rows(cur)
        out["partitioning"] = part[0] if part else None
    return out


@mcp.tool()
def list_procedures(schema: str) -> dict[str, Any]:
    """Inventory of PL/SQL code in `schema` for converting it to ClickHouse:
    procedures, functions, packages and triggers with status and size, the
    tables each one depends on (ALL_DEPENDENCIES — read vs write is not
    distinguished; read the code), and DBMS_SCHEDULER jobs that run them
    (schedule = the refresh cadence to reproduce). Read the code with
    `get_source`."""
    b = {"s": schema}
    with _cursor() as cur:
        cur.execute(
            "SELECT o.object_name AS name, o.object_type AS type, o.status, "
            "       (SELECT COUNT(*) FROM all_source s WHERE s.owner = o.owner "
            "          AND s.name = o.object_name AND s.type = o.object_type) AS lines "
            "FROM all_objects o WHERE o.owner = UPPER(:s) "
            "  AND o.object_type IN ('PROCEDURE','FUNCTION','PACKAGE','PACKAGE BODY','TRIGGER') "
            "ORDER BY o.object_type, o.object_name",
            b,
        )
        objects = _rows(cur)
        cur.execute(
            "SELECT name, type, referenced_name, referenced_type "
            "FROM all_dependencies WHERE owner = UPPER(:s) "
            "  AND type IN ('PROCEDURE','FUNCTION','PACKAGE BODY','TRIGGER') "
            "  AND referenced_owner = UPPER(:s) "
            "  AND referenced_type IN ('TABLE','VIEW','PROCEDURE','FUNCTION','PACKAGE') "
            "ORDER BY name, referenced_name",
            b,
        )
        dependencies = _rows(cur)
        cur.execute(
            "SELECT job_name, job_type, job_action, repeat_interval, enabled, "
            # TZR as text: python-oracledb thin can't decode named zones (DPY-3022)
            "       state, TO_CHAR(last_start_date, 'YYYY-MM-DD HH24:MI TZR') AS last_start_date, "
            "       TO_CHAR(next_run_date, 'YYYY-MM-DD HH24:MI TZR') AS next_run_date, comments "
            "FROM all_scheduler_jobs WHERE owner = UPPER(:s) ORDER BY job_name",
            b,
        )
        jobs = _rows(cur)
    return {"objects": objects, "dependencies": dependencies, "scheduler_jobs": jobs}


@mcp.tool()
def get_source(schema: str, name: str) -> dict[str, Any]:
    """Full source code of one procedure / function / package / trigger
    (all types stored under `name`, e.g. PACKAGE and PACKAGE BODY)."""
    with _cursor() as cur:
        cur.execute(
            "SELECT type, text FROM all_source "
            "WHERE owner = UPPER(:s) AND name = UPPER(:n) ORDER BY type, line",
            {"s": schema, "n": name},
        )
        parts: dict[str, list[str]] = {}
        for typ, text in cur.fetchall():
            parts.setdefault(typ, []).append(text)
    if not parts:
        raise ValueError(f"no source found for {schema}.{name}")
    return {"name": f"{schema}.{name}".upper(), "source": {t: "".join(v) for t, v in parts.items()}}


@mcp.tool()
def run_select_query(sql: str, max_rows: int = 200) -> list[dict[str, Any]]:
    """Run ONE read-only SELECT / WITH statement and return its rows.

    Use Oracle SQL. A `FETCH FIRST n ROWS ONLY` cap is appended when the
    statement has none. Unqualified table names resolve against the
    connecting user's schema; qualify them (`TPCH.ORDERS`) otherwise.
    DML, DDL, PL/SQL and multi-statement input are refused — run DDL
    against the target with the clickhousectl MCP.
    """
    try:
        statement = guard(sql, max_rows=max_rows)
    except SqlNotAllowed as exc:
        raise ValueError(str(exc)) from exc
    return _query(statement)


if __name__ == "__main__":
    mcp.run(transport="sse")
