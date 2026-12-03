# Step 3 — Validate row-count parity

The migration from step 2 has finished (the dashboard's Migration tab shows
every table `done`). Confirm the target matches the source before anyone
rewrites a query against it.

`Validator` reads the tables registered in the run's `run_tables` rows, so
you don't re-list them — pass the same `run_id`.

```python
from migrationkit import Validator, OracleSource, ClickHouseTarget

v = Validator(
    run_id="<run_id-from-step-2>",
    source=OracleSource("{database}"),
    target=ClickHouseTarget.from_env(),
    target_database="<target-db-from-step-1>",
)
result = v.validate()
print(result)
```

This is a short script — dispatch it with `run_python` (not
`run_python_background`); it returns in seconds.

## Rules

- Use the **same `run_id`** as step 2. A new one has no `run_tables` rows
  and validates nothing.
- Do not hand-write per-table `count()` comparisons; `Validator` writes
  the `validations` rows the dashboard's Validation tab reads.
- If a table mismatches, **stop and report it**. Do not re-run the
  migration for that table without telling the partner — a partial
  re-insert without a `TRUNCATE` first duplicates rows.
- After parity passes, spot-check one money column and one JSON key with a
  `SUM` / `COUNT` on both sides (`oracle-source.run_select_query` vs
  `clickhousectl`) and report it — that's what a DBA will ask next.

## When you're done

Report per-table parity in chat and point at the Validation tab. Step 4
(Convert Procedures) runs when the partner clicks it.
