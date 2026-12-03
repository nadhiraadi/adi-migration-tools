# Step 5 — Rewrite the analytical queries for ClickHouse

Data is migrated and validated. Translate the partner's Oracle SQL to
ClickHouse SQL. **This step is chat-only — write no Python.** Use
`clickhousectl` `run_query` to check that each rewritten query runs and
returns sensible results.

## The queries

```sql
{olap_queries}
```

## Rewrite each one

For every query: show the original, the ClickHouse version, and a one-line
note on what changed and why. Then run the ClickHouse version and report
the row count returned.

## Oracle → ClickHouse dialect differences

| Oracle | ClickHouse | Note |
|---|---|---|
| `FETCH FIRST n ROWS ONLY` / `ROWNUM <= n` | `LIMIT n` | |
| `NVL(a, b)` / `NVL2` | `ifNull(a, b)` / `if(isNotNull(a), b, c)` | `coalesce` works too |
| `DECODE(x, a, r1, b, r2, d)` | `CASE x WHEN a THEN r1 WHEN b THEN r2 ELSE d END` / `transform()` | |
| `TRUNC(d)` | `toDate(d)` | |
| `TRUNC(d, 'MM')` / `'YYYY'` | `toStartOfMonth(d)` / `toStartOfYear(d)` | |
| `TO_CHAR(d, 'HH24')` | `toHour(d)` / `formatDateTime(d, '%H')` | |
| `ADD_MONTHS(d, n)` | `addMonths(d, n)` | |
| `EXTRACT(YEAR FROM d)` | `toYear(d)` | `EXTRACT` also works |
| `JSON_VALUE(c, '$.a.b')` | `JSONExtractString(c, 'a', 'b')` or `c.a.b` on a `JSON` column | |
| `SYSDATE` / `SYSTIMESTAMP` | `now()` / `now64()` | |
| `a \|\| b` | `concat(a, b)` | `\|\|` also works |
| `TRIM` on `CHAR(n)` | drop it if step 2 already trimmed | |
| `SELECT … FROM dual` | `SELECT …` | |
| `''` is `NULL` | `''` is a value | Rewritten `IS NULL` predicates may need `= ''` too |
| `MINUS` | `EXCEPT` | |
| `CONNECT BY` | recursive CTE / `arrayJoin(range())` | |
| Inline view with analytic filter | same — or `QUALIFY` is **not** needed | ClickHouse supports subquery form |
| Default `NULLS LAST` on `ASC` | explicit `NULLS LAST` | State the ordering |

## Rules

- Do not change the *meaning* of a query to make it run. If a rewrite
  can't be exact, say so and explain the difference.
- Where step-1 decisions make a query simpler (a JSON key extracted to a
  typed column, the materialized view recreated), use the simpler form
  and point out the win.
- Keep the result shape identical — same columns, same order, same names —
  so step 6 can benchmark source against target fairly.

## Save each rewrite as a view

After a rewrite runs successfully, also save it in the target database
so the partner can open it in the ClickHouse Cloud console (Tables list):

```sql
CREATE OR REPLACE VIEW <target_db>.q<N>_<short_snake_name> AS <rewritten query>
```

Number them in source order (`q1_revenue_by_shipdate`, `q2_top_customers`,
…). Drop a trailing `ORDER BY … LIMIT` only if ClickHouse rejects it in a
view; otherwise keep the query exactly as benchmarked. Don't save queries
that only read another view.

## When you're done

Present the rewritten set as a single SQL block the partner can copy, list
the `q<N>_…` views you saved, and tell the partner to click step 6
(Benchmark) — it reads your rewrites from this chat.
