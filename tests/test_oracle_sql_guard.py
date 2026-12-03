"""Unit tests for the Oracle MCP read-only statement guard.

    python3 -m pytest tests/test_oracle_sql_guard.py -v

Loaded by path under its own module name so it doesn't collide with the
Databricks `sql_guard` module when both test files run in one session.
"""
import importlib.util
from pathlib import Path

import pytest

_path = Path(__file__).resolve().parents[1] / "docker" / "oracle-mcp" / "sql_guard.py"
_spec = importlib.util.spec_from_file_location("oracle_sql_guard", _path)
g = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(g)


@pytest.mark.parametrize("sql", [
    "SELECT * FROM orders",
    "WITH x AS (SELECT 1 a FROM dual) SELECT * FROM x",
    "SELECT * FROM t1 UNION ALL SELECT * FROM t2",
    "SELECT JSON_VALUE(o_metadata, '$.channel') FROM orders",
])
def test_select_gets_row_cap(sql):
    assert g.guard(sql, max_rows=7).endswith("FETCH FIRST 7 ROWS ONLY")


def test_existing_cap_kept_and_semicolon_stripped():
    assert g.guard("SELECT * FROM orders FETCH FIRST 5 ROWS ONLY;") == \
        "SELECT * FROM orders FETCH FIRST 5 ROWS ONLY"


@pytest.mark.parametrize("sql", [
    "DELETE FROM orders",
    "UPDATE orders SET o_comment = 'x'",
    "INSERT INTO orders SELECT * FROM orders",
    "MERGE INTO a USING b ON (a.id = b.id) WHEN MATCHED THEN UPDATE SET a.x = 1",
    "CREATE TABLE x (a NUMBER)",
    "DROP TABLE orders",
    "TRUNCATE TABLE orders",
    "BEGIN DELETE FROM orders; END;",
    "SELECT 1 FROM dual; DROP TABLE orders",
    "EXPLAIN PLAN FOR SELECT 1 FROM dual",
    "GRANT SELECT ON orders TO public",
    "",
])
def test_rejected(sql):
    with pytest.raises(g.SqlNotAllowed):
        g.guard(sql)
