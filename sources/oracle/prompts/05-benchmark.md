# Step 6 — Benchmark source vs target

Run the same analytical workload on Oracle and on ClickHouse Cloud and
compare server-side execution time.

`Benchmarker` pairs each source query with its target rewrite, times both,
and writes the `benchmarks` rows the dashboard's Benchmark tab reads.

```python
from migrationkit import Benchmarker, OracleSource, ClickHouseTarget

b = Benchmarker(
    run_id="<run_id-from-step-2>",
    source=OracleSource("{database}"),
    target=ClickHouseTarget.from_env(),
    target_database="<target-db-from-step-1>",
)
result = b.benchmark(queries=[
    {
        "name": "Q1: <short description>",
        "source_sql": "<oracle query 1, no trailing semicolon>",
        "target_sql": "<clickhouse query 1>",
    },
    # … one dict per query from step 5.
])
print(result)
```

`run_python` is fine for this workload size.

## Rules

- Use the **same `run_id`** as step 2 so the dashboard associates the
  benchmark with the migration.
- Pass the step-5 rewrites verbatim. Benchmarking a hand-tuned target
  query against an untuned source query is not a comparison.
- **Strip trailing semicolons** from the Oracle SQL — python-oracledb
  rejects them (`ORA-00933`).
- Oracle `server_ms` comes from `V$SQL.ELAPSED_TIME`. If it is `None`
  the dashboard shows wall-clock — say so rather than presenting wall time
  as server time.
- This Oracle is a local single-container Oracle Free with a warm buffer
  cache; ClickHouse Cloud is remote. Say that plainly when comparing.

## When you're done

Report the per-query comparison and the aggregate speed-up, and point at
the Benchmark tab. Be honest about queries where ClickHouse is slower —
those are step 7's input.
