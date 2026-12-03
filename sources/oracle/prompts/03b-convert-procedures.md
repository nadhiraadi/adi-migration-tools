# Step 4 — Convert the stored procedures to ClickHouse pipelines

The tables are migrated and validated. The source also has
transformation logic in PL/SQL stored procedures (a bronze → silver → gold
medallion pipeline). ClickHouse has no stored procedures, so re-express what
each procedure **does** with ClickHouse objects, then prove the output matches
Oracle.

- **Source schema:** `{database}` (Oracle)
- **Target database:** the ClickHouse database from step 1
- **Run:** the `run_id` from step 2

## 1. Inventory the procedures

Use the `oracle-source` MCP:

1. `list_procedures(schema)` — procedures, their table dependencies, and the
   `DBMS_SCHEDULER` jobs that run them.
2. `get_source(schema, name)` for **every** procedure. Read the code; don't
   guess from names.

Show the partner one table: procedure → what it does (reads / writes /
logic) → called by / schedule.

## 2. Map each procedure to a ClickHouse pattern

| Procedure does | ClickHouse replacement |
|---|---|
| Cleans / casts / filters raw rows into a curated table, `MERGE` upsert by key with a watermark | Target table `ReplacingMergeTree(<version col>)` ordered by the key + a **materialized view** from the raw table. Runs on every insert, so the watermark table is no longer needed |
| `DELETE` + `INSERT` full rebuild of an aggregate on a schedule | **Refreshable materialized view** `REFRESH EVERY …` writing `TO` the gold table (atomic replace on each refresh) |
| Orchestrator calling other procedures in order | Refresh schedule on each view (`DEPENDS ON` when one gold view must wait for another) |
| `DBMS_SCHEDULER` job | The `REFRESH EVERY … OFFSET …` clause (ClickHouse Cloud schedules in UTC — convert from the job's time zone and say so) |
| Run log / exception handling / rollback | Built in: a failed refresh leaves the previous result in place; history is in `system.view_refreshes` and `system.query_log` |
| `VALIDATE_CONVERSION(x AS NUMBER) = 1` | `toDecimal64OrNull(x, s) IS NOT NULL` / `toUInt64OrNull(x) IS NOT NULL` |
| `TRIM`, `UPPER`, `TO_DATE(x, fmt)` | `trimBoth`, `upper`, `parseDateTime(x, '%Y-%m-%d %H:%i:%s')` |

Present the mapping and the DDL you will run, and ask the partner to confirm
before executing.

## 3. Build it (via `clickhousectl`)

The step-2 copies of the procedure-maintained tables (silver / gold) are only
a snapshot of Oracle's last run. Replace them:

1. `DROP TABLE` the snapshot copy, `CREATE TABLE` it again with the new engine
   (same name and columns, so the Validation tab still lines up).
2. `CREATE MATERIALIZED VIEW <name>_mv TO <table> AS SELECT … FROM <bronze>`
   for insert-time transforms.
3. Backfill once: `INSERT INTO <table> SELECT …` — the **same** SELECT as the
   view (a materialized view only sees rows inserted after it exists).
4. `CREATE MATERIALIZED VIEW <name>_rmv REFRESH EVERY … TO <gold> AS SELECT …`
   for scheduled rebuilds, then run it now:
   `SYSTEM REFRESH VIEW <db>.<name>_rmv` followed by
   `SYSTEM WAIT VIEW <db>.<name>_rmv`.

Pitfalls that will break the conversion:

- **Alias shadowing.** In ClickHouse a `SELECT` alias hides the source column
  with the same name, also in `WHERE` (`toDecimal64OrNull(trimBoth(amount), 2)
  AS amount` makes `amount` in `WHERE` the Decimal). Give the source table an
  alias and qualify every source column: `FROM bronze_orders_raw AS r …
  trimBoth(r.amount)`.
- **`FINAL`.** A `ReplacingMergeTree` keeps old versions until a background
  merge. Read it with `FINAL` in the gold views and in every check.
- Keep money as `Decimal`, and keep Oracle's business rules exactly (filters
  such as excluded statuses, rounding).
- Leave the watermark and run-log tables as migrated data; say they are no
  longer used.

## 4. Prove it matches Oracle

For every rebuilt table, compare with Oracle using `oracle-source`
`run_select_query` and `clickhousectl`: row count plus the sum of each money /
count column (silver with `FINAL`). Show one table: table, Oracle, ClickHouse,
match ✓/✗. Stop and explain any difference before going on.

Then refresh the dashboard's Validation tab. Merge the replacing table first,
or `count()` includes old versions:

```sql
OPTIMIZE TABLE <db>.<silver table> FINAL
```

```python
from migrationkit import Validator, OracleSource, ClickHouseTarget
print(Validator(run_id="<run_id-from-step-2>", source=OracleSource("{database}"),
                target=ClickHouseTarget.from_env(),
                target_database="<target-db>").validate())
```

Run that with `run_python`.

## When you're done

Summarise in chat: each procedure and the ClickHouse object that replaced it
(with its schedule), and the Oracle vs ClickHouse comparison. Then tell the
partner to click step 5 (Rewrite Queries). Don't write the migration summary
here; step 7 (Optimize) closes the migration.
