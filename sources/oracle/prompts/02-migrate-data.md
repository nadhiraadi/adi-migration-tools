# Step 2 — Migrate data using `migrationkit`

The target schema from step 1 is in place. Copy the data from Oracle into
ClickHouse Cloud with the `migrationkit` library — it handles batching,
per-batch checkpointing, pause/resume/cancel, and the live progress events
the dashboard renders.

Oracle has no native unload to object storage here, so **every table uses
the direct path** (`m.add_table`). At this dataset size that is fine.

## What to write

One Python script, dispatched with `run_python_background`, confirmed with
ONE `tail_python_job` call.

```python
import time
from migrationkit import Migrator, OracleSource, ClickHouseTarget

m = Migrator(
    run_id=f"migrate-oracle-{int(time.time())}",
    source=OracleSource("{database}"),
    target=ClickHouseTarget.from_env(),
    # REQUIRED: the ClickHouse Cloud database from step 1.
    target_database="<target-db-from-step-1>",
)

# `target_table` is a BARE name — never `db.table`. Do the Oracle-side
# clean-up in SQL where it is simplest (TRIM on CHAR, TRUNC on DATE,
# SYS_EXTRACT_UTC on TIMESTAMP WITH TIME ZONE).
m.add_table(
    name="customer",
    source_query="SELECT c_custkey, c_name, ..., SYS_EXTRACT_UTC(c_created_at) AS c_created_at FROM customer",
    target_table="customer",
    batch_size=50_000,
)
# … one m.add_table(...) per source table, largest last.

m.run()
```

Chat-side flow:

```text
1.  call: write_workspace_file(path="migrate.py", content=<script above>)
2.  call: run_python_background(code=<the script>)            ← capture job_id
3.  call: tail_python_job(job_id=..., max_wait_seconds=5)     ← ONE call, confirm status=running
4.  reply in chat: "Migration <run_id> is running — watch the dashboard."
```

**No polling loop after that.** The dashboard streams progress over SSE.

## Rules

- **Credentials come from the environment — never ask for them.** Always
  use `source=OracleSource.from_env()` and `target=ClickHouseTarget.from_env()`.
  Never read your own env vars (`PG_*`, `DB_*`, …), never open a
  manual driver connection, and never ask the user for hosts or passwords.

- Always pass `target_database=` to `Migrator(...)` and bare names to
  `target_table`. A qualified `db.table` raises `ValueError`.
- `OracleSource("<schema>")` sets the session's `CURRENT_SCHEMA`, so bare
  table names in `source_query` resolve to that schema.
- **Row dict keys are lowercase** — `iter_batches` lowercases Oracle's
  upper-case column names. Write any `transform=` lambda in lowercase.
- Value types arriving in Python — see "Python value types" in your
  Oracle source instructions. In short: `DATE` → `datetime`, JSON CLOB →
  `dict`, `TIMESTAMP WITH TIME ZONE` → select it as
  `SYS_EXTRACT_UTC(col)`.
- A ClickHouse `Date` column needs a Python `date`, not a `datetime` — use
  a `transform=` with `.date()`, or make the target `DateTime`.
- `batch_size`: 50k–100k. Never above 500k.

## When you're done

Tell the partner the migration is **running** (not "complete") and point at
the dashboard. Step 3 runs when they click it.
