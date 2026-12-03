# MigrationRoom v2 — Design Spec

**Date:** 2026-09-26
**Status:** Draft, awaiting review
**Base:** fork of ClickHouse/MigrationRoom @ `3bb1f7a` (Apache 2.0, keep LICENSE + attribution)

---

## 1. Goal

Turn MigrationRoom from a LibreChat-based demo playground into an
agent-driven migration tool that a consulting team can use both for
presales demos and for **real client production migrations** into
**ClickHouse Cloud**.

### Sources (v2 scope)

| Source | Status in v1 fork | v2 |
|---|---|---|
| PostgreSQL | exists | port + harden |
| MySQL | — | new |
| Oracle | — | new |
| Snowflake | exists | port + harden |
| BigQuery | exists | port + harden |
| Iceberg (AWS S3 + AWS Glue catalog) | — | new |
| ClickHouse OSS, Databricks | exist | **removed** |

Target: ClickHouse Cloud only.

### Workload assumptions

- 100–500 tables per migration; 10–20 % of them are large (1–5 B rows).
- An AWS S3 bucket is available for staging.
- Single user, deployed on one VM.

### Success criterion

A consultant can take a ~300-table Oracle schema through
connect → scope → schema approval → parallel load → validation →
incremental sync → signed report, and every phase survives a crash and
resumes without data loss or duplication.

### Definition of done (per migration)

1. Every selected table has validation status `PASS` at its chosen
   validation level against the final snapshot.
2. Every lossy / risky mapping has an explicit, recorded acknowledgement.
3. The final sync run completed with zero unresolved failures.
4. The report has been generated and exported.

---

## 2. Key decisions

| Decision | Choice | Why |
|---|---|---|
| Who drives the migration | **LLM agent**, via typed tools | User choice; flexibility + demo value |
| Agent runtime | **Own agent loop** in the backend (Claude API first) | Real approval gates, project-bound chat, dynamic connections |
| LibreChat, MongoDB, per-source MCP containers | **Removed** | Could not enforce gates; static credentials; quirks |
| Free-form `run_python` | **Removed** | Unsafe and non-repeatable on client data; replaced by typed tools |
| Backend | Python + FastAPI | Best drivers for Oracle/Snowflake/BigQuery/pyiceberg live in Python |
| State + job queue | **PostgreSQL only** (`procrastinate` queue) | Concurrent writers, durable jobs, no Redis |
| Existing code reused | `migrationkit` (Source ABC, Migrator checkpoint/pause/events, S3/GCS staging), per-source prompts | ~40 % of the fork survives |
| Incremental | Full load + incremental sync (no CDC) | User choice |

---

## 3. Architecture

```
Browser ──HTTPS──> nginx
                    ├─ /        → ui   (React SPA, static)
                    └─ /api/*   → api  (FastAPI: REST + SSE + agent loop + tools)
                                   │
                         postgres (state + job queue)
                                   │
                                 worker ×N (same image, procrastinate worker)
                                   │
   Sources: Postgres · MySQL · Oracle · Snowflake · BigQuery · Iceberg(Glue)
   Staging: S3 (Parquet)          Target: ClickHouse Cloud
```

Containers: `nginx`, `ui`, `api`, `worker`, `postgres`. Compose profile
`demo` adds bundled Postgres, MySQL and Oracle Free with seed data.

- **api** — REST for UI, SSE event stream, agent loop, tool
  implementations, connection store.
- **worker** — executes queued jobs (chunk extract/load, validation,
  sync, benchmark). Scale by replicas / concurrency setting.
- **postgres** — all state, event log, job queue.

### 3.1 Connection store

- Table `connections`; secrets encrypted with Fernet, key from
  `MR_SECRET_KEY` in `.env`.
- Secrets never returned to the browser after save.
- Honest scope: protects DB dumps/backups, not a compromised VM.
- Each source connection has an optional **read replica** connection
  used for validation and snapshot-heavy reads.

### 3.2 Connectors

Every source implements the extended `Source` interface:

```
list_schemas() / list_tables(schema)
describe_tables(tables)       -> columns, types, PK, partitions, stats, comments
column_stats(table)           -> min/max/null counts from optimizer stats
open_snapshot() / close_snapshot()
plan_chunks(table)            -> chunk list (partition-based, else PK range)
extract_chunk(chunk, stage)   -> Parquet on S3 (or native unload)
count / checksum(table, chunk, spec) -> aggregate checksum row
sample_rows(table, pks)
detect_changed_partitions(table, since)
```

| Source | Driver | Bulk path | Snapshot |
|---|---|---|---|
| Postgres | psycopg 3 | cursor → pyarrow → Parquet → S3 | `pg_export_snapshot()` shared by workers |
| MySQL | PyMySQL (SSCursor) | PK-range / partition → Parquet → S3 | `WITH CONSISTENT SNAPSHOT` per connection; multi-worker tables flagged *not snapshot-consistent* |
| Oracle | python-oracledb (thin) | partition / ROWID or PK range → Parquet → S3 | `AS OF SCN` |
| Snowflake | snowflake-connector | `COPY INTO @s3_stage` (existing) | `AT(TIMESTAMP => …)` |
| BigQuery | google-cloud-bigquery | `EXPORT DATA` → GCS (existing) | `FOR SYSTEM_TIME AS OF` |
| Iceberg | boto3 Glue + pyiceberg (metadata) | ClickHouse `icebergS3()` reads directly | fixed snapshot id |

Snapshot fallback: if the source cannot hold a run-wide snapshot
(Oracle undo retention too low, Postgres without replica on a busy
system), use **per-table snapshots** and record this in the report.
Scope phase checks `UNDO_RETENTION` (Oracle) and time-travel retention
(Snowflake/BigQuery) against the estimated load duration and warns.

### 3.3 Partition discovery (deterministic)

| Source | Metadata |
|---|---|
| Postgres | `pg_partitioned_table`, `pg_inherits` |
| MySQL | `information_schema.PARTITIONS` |
| Oracle | `ALL_PART_TABLES`, `ALL_PART_KEY_COLUMNS`, `ALL_TAB_PARTITIONS`, `ALL_TAB_SUBPARTITIONS` |
| Snowflake | `INFORMATION_SCHEMA.TABLES.CLUSTERING_KEY` (no user partitions) |
| BigQuery | `INFORMATION_SCHEMA.COLUMNS` / `PARTITIONS` |
| Iceberg | partition spec + transforms via pyiceberg |

Used for: ClickHouse `PARTITION BY` / `ORDER BY` hints (coarsened, e.g.
daily → `toYYYYMM`), chunk boundaries, per-partition validation, and
sync mode.

During Scope, a NULL check is run on partition key and watermark
columns (`count(*) WHERE col IS NULL`, or partition metadata where
cheaper) and stored per table.

---

## 4. Agent

### 4.1 Loop

- Runs in `api`; one loop per project conversation; messages persisted
  in `chat_messages`.
- Provider: Anthropic Claude (model configurable). Provider adapter
  interface kept minimal; other providers out of scope for v2.
- System prompt = base ClickHouse Cloud rules + ClickHouse
  `agent-skills` best practices + `sources/<src>/prompts/<phase>.md`.
- **Phase-scoped tools**: the agent only sees tools allowed in the
  current phase.
- Tool results containing source-derived text are wrapped and labelled
  as untrusted data (prompt-injection mitigation).

### 4.2 Tools

| Tool | Phase(s) | Gate |
|---|---|---|
| `list_schemas`, `list_tables`, `describe_tables`, `profile_table` | Scope, Schema | — |
| `run_source_select` | all | — (query guard) |
| `run_target_select` | all | — (read-only) |
| `propose_schema(tables)` | Schema | — (deterministic baseline) |
| `revise_table_ddl(table, ddl, reason)` | Schema | — (draft only) |
| `apply_schema(project)` | Schema | **approval** |
| `propose_load_plan(project)` | Load | — |
| `start_load(project, plan)` | Load | **approval** |
| `validate(project, tables?)` | Validate, Sync | — |
| `rewrite_query(sql)` / `benchmark(project, queries)` | Queries | — |
| `start_sync(project)` | Sync | **approval** |

A gated call suspends the loop, persists a pending `approvals` row, and
renders an approval card in the UI. The loop resumes with the decision
(approve / approve-with-edits / reject + comment).

### 4.3 Guardrails

- **Privacy mode** per project:
  - `metadata-only` (default): LLM never receives row values — only
    schemas, stats, aggregates, error messages with values redacted.
    `profile_table` returns stats only; `run_source_select` /
    `run_target_select` results are limited to aggregate queries.
  - `full`: samples and row-level selects allowed.
- **Query guard** on all agent-issued source SQL: SELECT-only parser
  check, statement timeout (default 60 s), row cap (default 1 000),
  reject unfiltered scans of tables above a size threshold. A
  read-only DB user is a documented prerequisite.
- `propose_schema` is deterministic (type-mapping library); the agent
  refines only. With 500 tables the agent focuses on large tables.

---

## 5. Workflow

```
1 Connect → 2 Scope → 3 Schema → 4 Load → 5 Validate → 6 Queries → 7 Sync → 8 Report
                         gate       gate                               gate
```

| Phase | Content |
|---|---|
| 1 Connect | Choose/create source, ClickHouse Cloud and S3 staging connections; test each |
| 2 Scope | Schema/table tree with rows, size, partition info; select tables. Range/precision profiling from optimizer stats; NULL checks on partition/watermark columns |
| 3 Schema | Baseline DDL for all tables, agent refinements with reasons, per-table diff. **Risk-based approval** (see 5.1). `apply_schema` creates tables |
| 4 Load | Plan per table: strategy (direct / S3 / GCS / native Iceberg), chunks, sync mode, validation level. **Approval**, then workers run |
| 5 Validate | Per-table, per-partition results at chosen level (see §6) |
| 6 Queries | Upload/paste client queries; agent rewrites; benchmark source vs target (server-side timings) |
| 7 Sync | Incremental catch-up (see §7); repeatable until cutover; each run **approved** |
| 8 Report | HTML + PDF: scope, mappings, DDL, load stats, validation evidence, benchmarks, approvals log, snapshot consistency notes |

Phases are re-enterable. Changing DDL of an already loaded table marks
it `needs_reload`.

### 5.1 Risk-based schema approval

Each mapping is classified:

- **clean** — lossless (bulk approvable).
- **risky** — each needs an explicit, recorded acknowledgement:
  precision/scale loss, `NUMBER` without precision → float, timestamp
  precision reduction, nullability change, charset conversion, source
  min/max outside target type range (ClickHouse `Date` 1970–2149,
  `DateTime64` 1900–2299), unsigned/overflow cases, Oracle `''`→NULL
  semantics, `CHAR(n)` padding.

Out-of-range values **block** the gate until a rule is chosen per
column: widen type, make `Nullable` + null out-of-range, or clamp (with
logged count).

Tables using watermark sync get `ReplacingMergeTree(<watermark_col>)`
with the PK in `ORDER BY`.

---

## 6. Load and validation

### 6.1 Chunking and idempotency

- Chunk boundaries: source partitions; else PK ranges; else ROWID
  ranges (Oracle). Target chunk size configurable (default ~5 M rows).
- Each chunk = one `procrastinate` job; retry 3× with backoff, then
  `failed`; run continues; UI offers "retry failed".
- **Idempotent load**: every chunk insert uses
  `insert_deduplication_token = <run_id>:<chunk_id>` (with
  `insert_deduplicate=1`). Fallback where tokens don't apply: load
  chunk into a per-chunk staging table, then move into target.
- Pause/cancel honoured at chunk boundaries.
- Full reloads load into `<table>__reload`, validate, then
  `EXCHANGE TABLES` atomically.

### 6.2 Validation levels (chosen per table in the load plan)

| Level | Checks |
|---|---|
| Basic | Row count per partition/chunk |
| Standard (default) | Basic + aggregate checksums on PK, numeric, date/time columns + cross-term checksum + sample |
| Deep | Standard on every column + larger sample |

Aggregate rules:

| Type | Aggregates | Comparison |
|---|---|---|
| all | count, null count | exact |
| integer / decimal | sum, min, max (sum computed modulo a large prime / widened type to avoid overflow) | exact |
| float | min, max, sum | relative tolerance 1e-9 |
| date / timestamp | min, max, sum(UTC epoch) | exact after UTC normalisation |
| string | sum(char length), empty-string count | exact; explicit char-length functions both sides; `CHAR` rtrim rules; Oracle `''`/NULL rule applied |
| JSON / array / struct | count, null count | exact |

- **Cross-term checksum**: `sum((hash(pk) mod P) * f(col))` — detects
  values attached to the wrong rows.
- **Sample size** derived from a target detection rate; the report
  states the guarantee (e.g. ≥ 99 % confidence corruption < 0.01 %).
  Sampling is disabled in `metadata-only` mode for the LLM but still
  executed and compared inside the worker (values never leave it).
- All aggregates for a table computed in **one scan** per side.
- Watermark (`ReplacingMergeTree`) tables: validate per partition using
  `uniqExact(pk)` or `count()` after `OPTIMIZE … FINAL` per partition.
- Checksums are computed per partition **at load time**; cutover
  re-checks only partitions changed since.
- Validation reads prefer the read-replica connection if configured.

---

## 7. Incremental sync

Per-table sync mode, decided during Scope and shown in the load plan:

1. **Watermark** — table has a watermark column (e.g. `updated_at`)
   with no NULLs → copy rows with `wm > last_wm - overlap` (overlap
   default 1 h, configurable). `ReplacingMergeTree` absorbs overlaps
   and updates.
2. **Partition reload** — else, if partitioned and partition key has no
   NULLs → reload changed partitions. Change detection:
   Oracle (partition stats / `ORA_ROWSCN`), BigQuery
   (`PARTITIONS.last_modified_time`), Iceberg (snapshot diff),
   Snowflake (n/a — clustering only → falls to 3 unless watermark),
   Postgres/MySQL (cannot detect → reload last N partitions, N set by
   user).
3. **Full reload** — else (no partition column, or NULLs in partition
   key, or NULLs in watermark). Reason shown in plan, e.g.
   *"full reload: NULL partition values (12 403 rows)"*.

Deletes are not captured by watermarks; per-partition count +
checksum at cutover flags affected tables for reload.

---

## 8. UI

- **Projects** — list with phase progress; new-project wizard.
- **Connections** — per-type forms (Oracle host/port/service or SID;
  Iceberg region/Glue catalog/credentials or IAM role/S3 path; BigQuery
  SA JSON upload; ClickHouse Cloud; S3 staging; optional read replica);
  "test connection".
- **Project workspace** — stepper on top; phase workspace left; agent
  chat right; approval cards in chat.

| Phase | Workspace |
|---|---|
| Scope | Schema/table tree with checkboxes, size, rows, partitions, warnings |
| Schema | Table list (clean/risky/blocked) + side-by-side source DDL / CH DDL / reasons; inline edit; per-item acknowledgements |
| Load | Plan table; live throughput, ETA, per-table chunk grid, failed chunks + retry |
| Validate | Per-table pass/fail → per-partition, per-column detail |
| Queries | Original vs rewritten SQL; source vs target ms |
| Sync | Mode per table, last watermark/partition, run history |
| Report | Preview + HTML/PDF download |

Live updates via SSE from the `events` table (existing pattern kept).

---

## 9. Data model (Postgres)

`connections`, `projects`, `project_tables` (selection, stats, partition
info, NULL checks, DDL draft/applied, risk items, strategy, sync mode,
watermark, validation level), `approvals` (kind, payload, decision,
edits, acknowledgements, timestamp), `runs` (load / sync / validate /
benchmark; snapshot id/SCN/timestamp), `chunks` (range, status,
attempts, rows, S3 path, dedup token, checksum), `validations`
(table, partition, check, source value, target value, result),
`events`, `chat_messages`, `queries` (original, rewritten, timings),
plus `procrastinate` tables. Migrations with Alembic.

---

## 10. Resource sizing

| Workload | vCPU | RAM | Disk |
|---|---|---|---|
| Cloud sources only | 4 | 16 GB | 50 GB |
| Oracle / Postgres / MySQL at 1–5 B rows, 8 workers | 8–16 | 32 GB | 100 GB |

Known heavy points and mitigations:

- Snapshot over long loads (Oracle undo, Postgres vacuum) → per-table
  snapshot fallback, replica reads, pre-flight retention check.
- Cutover checksum inside freeze window → checksums at load time,
  re-check changed partitions only.
- Range profiling → optimizer stats, exact check in validation pass.
- `uniqExact` on huge tables → per-partition.
- Worker extraction (PG/MySQL/Oracle) ~1 core + 0.5–2 GB per worker;
  worker count configurable.

---

## 11. Testing

| Tier | When | Content |
|---|---|---|
| Unit | every commit | type mappers (golden files per source), sync-mode decision incl. NULL cases, checksum SQL generators, SQL guard, chunk planner, risk classifier |
| Integration | every commit | containers: Postgres, MySQL, Oracle Free, ClickHouse server, MinIO; per-source edge-type corpus (zero dates, year 0001, unsigned BIGINT, NaN/Infinity, LOBs, CHAR padding, `''` vs NULL, multibyte Unicode, NULL partition keys) |
| Validator mutation | every commit | inject timezone shift, truncation, dropped rows, duplicates, row misassociation, decimal scale change, delete+insert with equal count — each must be detected |
| Agent contract | every commit | scripted fake LLM replays tool sequences: gates, phase tool scoping, privacy mode, resume after approval |
| Agent eval | pre-release, manual | real Claude on sample schemas; schema proposal quality |
| Real cloud | nightly / pre-release | Snowflake, BigQuery, Glue + S3, ClickHouse Cloud |
| Scale & chaos | pre-release | 1 B-row table on Postgres and Oracle; kill worker mid-load → resume, no duplicates, validation passes |

---

## 12. Build order

| M | Milestone |
|---|---|
| M0 | Foundation: new compose, Postgres state + Alembic, procrastinate, connection store, migrationkit on Postgres; remove LibreChat/Mongo/MCP containers |
| M1 | Vertical slice Postgres → ClickHouse Cloud: agent loop, typed tools, gates, Connect/Scope/Schema/Load/basic Validate, core UI |
| M2 | Correctness core: snapshots, idempotent chunks, range profiling, risk approval, checksum validation, privacy modes, query guard, mutation suite |
| M3 | Sources: MySQL, Oracle, Snowflake port, BigQuery port, Iceberg/Glue |
| M4 | Sync: mode decision, overlap, partition change detection, `EXCHANGE TABLES` reload |
| M5 | Queries + benchmark, report (HTML/PDF), definition-of-done check |
| M6 | Demo profile with bundled seeded Postgres, MySQL, Oracle Free |

M1 = first end-to-end migration. M2 = minimum bar for client data.

---

## 13. Out of scope (v2)

- CDC / continuous replication (use ClickHouse ClickPipes if needed).
- Multi-user, roles, SSO.
- LLM providers other than Anthropic.
- Iceberg catalogs other than Glue; storage other than S3.
- Targets other than ClickHouse Cloud.
- Views, stored procedures, triggers migration (reported as
  inventory only; agent may suggest ClickHouse equivalents in chat).
