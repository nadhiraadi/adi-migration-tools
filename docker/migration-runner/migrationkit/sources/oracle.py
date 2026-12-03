from __future__ import annotations

import os
import time
from decimal import Decimal
from typing import Any, Iterator

from .base import Source


def _to_int_if_integral(v: Decimal) -> int | Decimal:
    return int(v) if v == v.to_integral_value() else v


def _number_handler(cursor, metadata):
    """NUMBER(p,s>0) -> Decimal so money round-trips exactly into ClickHouse
    Decimal (the driver default is float). Bare NUMBER -> int when the value
    is integral, else Decimal. NUMBER(p,0) keeps the driver default (int)."""
    import oracledb

    if metadata.type_code is not oracledb.DB_TYPE_NUMBER:
        return None
    if metadata.scale and metadata.scale > 0:
        return cursor.var(Decimal, arraysize=cursor.arraysize)
    if metadata.precision == 0 and metadata.scale == -127:
        return cursor.var(Decimal, arraysize=cursor.arraysize,
                          outconverter=_to_int_if_integral)
    return None


def _connect(**overrides):
    import oracledb

    # CLOB as str (JSON-checked CLOBs arrive as dict regardless).
    oracledb.defaults.fetch_lobs = False
    params = dict(
        user=os.environ.get("ORACLE_USER", "tpch"),
        password=os.environ.get("ORACLE_PASSWORD", "playground"),
        host=os.environ.get("ORACLE_HOST", "oracle"),
        port=int(os.environ.get("ORACLE_PORT", "1521")),
        service_name=os.environ.get("ORACLE_SERVICE", "FREEPDB1"),
    )
    params.update(overrides)
    conn = oracledb.connect(**params)
    conn.outputtypehandler = _number_handler
    return conn


class OracleSource(Source):
    """Oracle source. The dashboard's "database" maps to an Oracle schema;
    the session's CURRENT_SCHEMA is set to it so the bare table names the
    Migrator/Validator emit (`SELECT * FROM orders`) resolve there."""

    source_type = "oracle"

    def __init__(self, schema: str, **connect_overrides: Any) -> None:
        self.database = schema
        self._conn = _connect(**connect_overrides)
        with self._conn.cursor() as cur:
            # Schema names come from env / the dashboard; quote to keep it
            # a single identifier.
            if '"' in schema:
                raise ValueError(f"invalid schema name: {schema!r}")
            cur.execute(f'ALTER SESSION SET CURRENT_SCHEMA = "{schema.upper()}"')

    @classmethod
    def from_env(cls) -> "OracleSource":
        return cls(os.environ.get("ORACLE_SCHEMA", "tpch"))

    @classmethod
    def list_databases_from_env(cls) -> list[str]:
        """Non-system schemas that own at least one table."""
        conn = _connect()
        try:
            with conn.cursor() as cur:
                cur.execute(
                    "SELECT DISTINCT LOWER(u.username) FROM all_users u "
                    "JOIN all_tables t ON t.owner = u.username "
                    "WHERE u.oracle_maintained = 'N' ORDER BY 1"
                )
                return [r[0] for r in cur.fetchall()]
        finally:
            conn.close()

    def count_rows(self, query: str) -> int:
        with self._conn.cursor() as cur:
            cur.execute(f"SELECT COUNT(*) FROM ({query}) mk_count")
            (n,) = cur.fetchone()
            return int(n)

    def iter_batches(
        self, query: str, batch_size: int
    ) -> Iterator[list[dict[str, Any]]]:
        with self._conn.cursor() as cur:
            cur.arraysize = min(batch_size, 10_000)
            cur.prefetchrows = cur.arraysize + 1
            cur.execute(query)
            # Oracle reports unquoted identifiers in UPPER case; the agent's
            # transform= lambdas and the rest of migrationkit use lowercase.
            columns = [d[0].lower() for d in cur.description]
            while True:
                rows = cur.fetchmany(batch_size)
                if not rows:
                    return
                yield [dict(zip(columns, r)) for r in rows]

    def execute_and_count(self, sql: str) -> tuple[int, float | None, float]:
        """`server_ms` from V$SQL.ELAPSED_TIME of the statement just run
        (found via this session's PREV_SQL_ID). Needs SELECT on V_$SQL and
        V_$SESSION (granted to the demo user by the seed script); without
        it `server_ms` is None and the dashboard falls back to wall_ms."""
        with self._conn.cursor() as cur:
            t0 = time.monotonic()
            cur.execute(sql)
            rows = cur.fetchall()
            wall_ms = (time.monotonic() - t0) * 1000.0
            server_ms = None
            try:
                cur.execute(
                    "SELECT s.elapsed_time / GREATEST(s.executions, 1) / 1000 "
                    "FROM v$sql s JOIN v$session x "
                    "  ON s.sql_id = x.prev_sql_id AND s.child_number = x.prev_child_number "
                    "WHERE x.sid = SYS_CONTEXT('USERENV', 'SID')"
                )
                row = cur.fetchone()
                # ponytail: average over all executions of this cursor, so a
                # re-run benchmark blends cold and warm timings.
                server_ms = float(row[0]) if row else None
            except Exception:
                pass
        return len(rows), server_ms, wall_ms

    def close(self) -> None:
        try:
            self._conn.close()
        except Exception:
            pass
