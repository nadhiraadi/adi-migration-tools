# Step 6 — Optimize the target schema

Use the dashboard's **Benchmark** tab to find queries that lag on the
target. For each one worth optimising, pick a single high-leverage
change, apply it via **clickhousectl**, then re-run the same
`Benchmarker.benchmark(...)` script from step 5 to capture the
before/after.

The ClickHouse Cloud best-practice rules attached to **clickhousectl**
— and the **clickhouse-docs** MCP for anything else — are the
authoritative guide for which optimisation pattern fits which symptom.
Don't guess; consult them before proposing DDL.

Re-running the benchmark overwrites prior rows for the same `run_id`
by `query_n`, so the **Benchmark** tab updates in place — the partner
sees the before/after just by glancing at it.

When you're done, tell the partner what you changed and by how much.
Leave further ideas as text, not code, then finish with the summary below.

## Close the migration with a summary

This is the last step. After the optimisation work (and any short
"further ideas" — at most 3 bullets, no code), end your **final message**
with the summary below. Nothing comes after it.

Build it from facts, not memory: earlier steps are in this conversation,
and confirm the current target state with one `clickhousectl` query
(row counts per table from `system.tables` / `count()` for the target
database). If a number is unknown, write "n/a" — never invent one.

Use exactly this structure (Markdown):

```markdown
## ✅ Migration summary — <Source> → ClickHouse Cloud

**Source:** `<source database/schema/dataset>`
**Target:** `<ClickHouse database>`
**Run:** `<run_id>`

| Step | Outcome |
|---|---|
| 1. Discover & design | <N> tables analysed; key type/engine/ORDER BY decisions in one line |
| 2. Migrate data | <total rows> rows in <duration>; path used (direct / staged) |
| 3. Validate | <N>/<N> tables matched (row counts) |
| 4. Rewrite queries | <N> queries translated; saved as `q1_…`–`qN_…` views |
| 5. Benchmark | ClickHouse faster on <x>/<N> queries; average speed-up <×> |
| 6. Optimize | <what changed> → <before ms> → <after ms> (or "no changes needed") |

**Schema highlights:** 2–4 bullets — the source-specific features and how they map (e.g. JSON, partitions, materialized views).

**Data in ClickHouse now:** one line per table: `table — rows`.

**Status:** Migration complete — data validated and queries benchmarked on ClickHouse Cloud.
```

If any step did not complete (validation mismatch, failed query), set
**Status** to "Migration complete with open items" and list them in one
line each instead.
