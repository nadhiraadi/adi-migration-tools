# Step 7 — Optimize the slow queries

Step 6 produced a per-query comparison. Take the queries where ClickHouse
Cloud did **not** win, or won by less than you'd expect, and improve them.

This step is chat reasoning plus DDL through `clickhousectl` — no
`migrationkit` script.

1. For each underperforming query, run `EXPLAIN indexes = 1` and read
   which parts and granules were scanned.
2. Diagnose: wrong `ORDER BY` prefix, missing projection, a partition key
   that prunes nothing, a `Nullable` column in the sort key, or a codec
   choice inflating reads.
3. Propose one change at a time, apply it with `run_query`, and re-time
   the query.
4. When you're done, tell the partner to click **Benchmark** again so the
   dashboard records the improved numbers against the same run.

Explain each change in terms of what ClickHouse does differently, not just
what you typed — the partner is evaluating the engine, not the syntax.

## When you're done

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
| 4. Convert procedures | <N> procedures → <N> materialized views + <N> refreshable views; outputs match Oracle on <N>/<N> tables |
| 5. Rewrite queries | <N> queries translated; saved as `q1_…`–`qN_…` views |
| 6. Benchmark | ClickHouse faster on <x>/<N> queries; average speed-up <×> |
| 7. Optimize | <what changed> → <before ms> → <after ms> (or "no changes needed") |

**Schema highlights:** 2–4 bullets — the Oracle-specific features and how they map (e.g. JSON, partitions, materialized views).

**Procedures:** one line per procedure: `NAME` → ClickHouse object (schedule).

**Data in ClickHouse now:** one line per table: `table — rows`.

**Status:** Migration complete — data, transformations and queries validated on ClickHouse Cloud.
```

If any step did not complete (validation mismatch, failed query), set
**Status** to "Migration complete with open items" and list them in one
line each instead.
