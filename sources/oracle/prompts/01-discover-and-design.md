# Step 1 — Discover the source and design the ClickHouse Cloud target schema

You are migrating from `{source}` to ClickHouse Cloud.

- **Source schema** (where the data lives today): `{database}` — an Oracle
  schema (user), selected by the partner in the dashboard. Use it as-is.
- **Target database** (where the data will land in ClickHouse Cloud): not
  chosen yet. Propose a name in this step and confirm with the partner.

If the partner has told you in this conversation to use a different
schema, follow their chat instruction instead.

## Source

Use the `oracle-source` MCP — **not** `run_python`. Its tools are
`list_schemas`, `list_tables`, `list_views`, `describe_table`, and
`run_select_query` (Oracle SQL, read-only).

1. `list_tables(schema)` — optimizer row counts, size, partitioning,
   comments, and which entries are materialized views.
2. Confirm exact row counts in ONE query:
   ```sql
   SELECT 'ORDERS' AS t, COUNT(*) AS n FROM orders
   UNION ALL SELECT 'LINEITEM', COUNT(*) FROM lineitem
   -- … one line per table
   ```
3. `describe_table(schema, table)` for every table. Read the
   constraints (an `IS JSON` check marks a JSON column), the virtual
   columns, and the partitioning section — not just the column list.
4. `list_views(schema)` for views and materialized views.
5. Inventory the Oracle-specific features you actually find. Do not assume
   any are present: `NUMBER` without precision, `DATE` values that carry a
   time of day, `TIMESTAMP WITH TIME ZONE`, `CLOB`/`BLOB`, JSON in a CLOB,
   `CHAR(n)` blank padding, virtual columns, interval/range partitioning,
   materialized views, `''`-is-`NULL` semantics.
6. Sample rows and check cardinality before designing types:
   ```sql
   SELECT * FROM <table> FETCH FIRST 5 ROWS ONLY
   SELECT COUNT(*), COUNT(<col>), COUNT(DISTINCT <col>) FROM <table>
   -- does a DATE column actually use the time part?
   SELECT COUNT(*) FROM <table> WHERE <date_col> <> TRUNC(<date_col>)
   ```
7. Identify fact vs dimension tables and the join graph from the FKs.
8. Note tables that stored procedures maintain (`BRONZE_*`, `SILVER_*`,
   `GOLD_*`, `ETL_*`; confirm with `list_procedures`). Design and migrate
   them like every other table now. Step 4 (Convert Procedures) converts the procedures and
   rebuilds the silver/gold tables as ClickHouse pipelines, so don't create
   materialized views for them in this step.

## Analytical workload

The partner will run these against the migrated data. Use them to choose
`ORDER BY` keys, partitioning, and projections — the ordering should come
from the columns in WHERE / JOIN / GROUP BY here, **not** from Oracle's
indexes or partition keys:

```sql
{olap_queries}
```

## Target

Use the `clickhousectl` MCP to:

1. Create the target database (suggested default `oracle_tpch`; confirm
   first).
2. `CREATE TABLE` for every source table (skip the materialized view's
   container table — recreate it as a ClickHouse materialized view or
   explain why not), following the ClickHouse Cloud best-practice rules
   attached to **clickhousectl**. Justify each engine, `ORDER BY`,
   `PARTITION BY`, and codec choice in chat.
3. Map Oracle types — the full table is in your Oracle source
   instructions. The decisions worth surfacing to the partner:
   - `NUMBER(p,0)` → smallest fitting `Int`/`UInt`; `NUMBER(p,s)` →
     `Decimal(p,s)`; bare `NUMBER` → check actual values, never `Float64`
     by default
   - `DATE` → `DateTime` (it has a time part) unless every value is
     midnight, then `Date` / `Date32`
   - `TIMESTAMP WITH TIME ZONE` → `DateTime64(6, 'UTC')`
   - JSON in a `CLOB` → `JSON`, or extract hot keys into typed columns
   - `CHAR(n)` → `LowCardinality(String)` / `String`, trimmed in step 2
   - virtual column → `MATERIALIZED` (stored) or `ALIAS` (computed)
4. **Handle nullable columns deliberately.** `describe_table` reports
   nullability. For each nullable column either declare `Nullable(<T>)`,
   or declare it non-Nullable with an explicit `DEFAULT` AND add a
   `transform=` lambda in step 2 mapping `None` to that default. Remember
   Oracle stores `''` as `NULL`.
5. Verify with `SHOW TABLES`.

## When you're done

Summarise the source schema, target database name, and the key schema
decisions in chat — later steps refer back to them. Do **not** insert any
data; that is step 2.
