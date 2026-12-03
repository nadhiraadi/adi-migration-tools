# Engineering handover

This repo is a fork of [ClickHouse/MigrationRoom](https://github.com/ClickHouse/MigrationRoom) (Apache 2.0) at upstream commit `3bb1f7a`. On top of upstream it adds an Oracle source, an optional "Convert Procedures" step, a restyled dashboard and stricter agent instructions. Upstream docs still apply: read the [README](../README.md) for the user flow and [adding-a-source.md](adding-a-source.md) for internals. This page covers what the fork changed and where to pick up.

## Current state

| Area | State |
|---|---|
| Architecture | Still upstream v1: LibreChat agents + MCP containers + `migration-runner`. Nothing from the v2 spec is built yet. |
| Oracle source | Working end to end against the bundled Oracle Free 23ai and ClickHouse Cloud. Built for the October 2026 demo. |
| Convert Procedures step | Working for Oracle. Proven to produce the same gold-table output as the PL/SQL on ClickHouse Cloud. |
| Postgres, BigQuery | Prompts and instructions tightened (see [Agent instructions](#agent-instructions)). |
| Snowflake, Databricks, ClickHouse OSS | Unchanged from upstream apart from the shared instruction rules. |
| v2 redesign | Draft spec only: [docs/superpowers/specs/2026-09-26-migrationroom-v2-design.md](superpowers/specs/2026-09-26-migrationroom-v2-design.md). |
| Tests | Unit tests only, no CI. |

`main` on GitHub is the local branch `v2-design`. The branch name is historical: it holds v1 code plus the fork's changes, not v2 code. Branch from `main` and open PRs against it.

## Running it locally

Prerequisites: Docker with 8 GB+ RAM (Oracle Free alone takes about 2 GB), `make`, `git`, `yq`, an LLM API key and a ClickHouse Cloud service.

```bash
git clone git@github.com:nadhiraadi/adi-migration-tools.git
cd adi-migration-tools
make setup        # clones ClickHouse/agent-skills, builds instructions, creates .env
# edit .env: LLM key + CLICKHOUSE_CLOUD_HOST / USER / PASSWORD
make up-oracle    # Postgres + ClickHouse OSS + Oracle
make up-demo      # Postgres + BigQuery + Oracle (needs BigQuery settings in .env)
```

Open `https://localhost/dashboard/` and sign in with `admin@playground.local` / `playground`. On first start Oracle seeds its schema in about 3 minutes; wait for `DATABASE IS READY TO USE!` in `docker compose logs oracle -f`.

Setup notes:

- `agent-skills/` is git-ignored, not a submodule. `make setup` clones it.
- If ports 80, 443, 5432, 8123 or 9000 are taken on your machine, add a `docker-compose.override.yml` that remaps the host ports. That file is git-ignored on purpose, so keep it local.
- Agent models come from `AGENT_PROVIDER` / `AGENT_MODEL` (and per-source `AGENT_MODEL_<SOURCE>`) in `.env`. After changing them, run `make reset-agent` so `librechat-init` recreates the agents. The demo ran on OpenAI `gpt-5`: lower OpenAI tiers cap `gpt-4o` and `gpt-4.1` at 30k tokens per minute, and a single agent request is about that size, so those models fail with HTTP 429.
- BigQuery: if your GCP org blocks service-account keys, put your own application-default credentials in `secrets/gcp-key.json`. A BigQuery sandbox project forces a 60-day partition expiry, so the demo `lineitem` table is clustered and not partitioned.

## Architecture in brief

1. A step tile in the dashboard loads `sources/<source>/prompts/<step>.md`, fills in the source database and run id, and sends it to the LibreChat agent for that source.
2. The agent reads the source through a read-only source MCP (for example `oracle-mcp`), runs DDL on ClickHouse Cloud through `clickhousectl-mcp`, and runs Python through the `migration-runner` MCP.
3. Data moves only through the `migrationkit` library inside `migration-runner`. `migrationkit` writes run state to SQLite at `/workspace/state/migrationkit.db`.
4. The `migration-runner` FastAPI streams that state over SSE, and the dashboard's Migration, Validation and Benchmark tabs render it.

| Path | Contents |
|---|---|
| `docker/migration-dashboard/` | React + Vite dashboard. The Docker image builds from `src/`; the committed `dist/` is a stale upstream artifact. |
| `docker/migration-runner/migrationkit/` | `Migrator`, `Validator`, `Benchmarker`, `Source` ABC in `sources/base.py`, one class per source, `api.py` (FastAPI). |
| `docker/oracle-mcp/` | Oracle source MCP server and its read-only SQL guard. |
| `sources/<id>/` | Per-source manifest, step prompts, sample OLAP queries, seed data. |
| `librechat/` | Agent system prompts and LibreChat config. |
| `scripts/` | Instruction build, runtime config build, agent reset, health checks. |

## Oracle source

| File | Role |
|---|---|
| `docker-compose.yml` services `oracle`, `oracle-mcp` | Behind the `oracle` compose profile. `oracle-mcp` listens on host port 8009. |
| `sources/oracle/docker/init/01-tpch.sql` | TPC-H shaped `tpch` schema plus Oracle-specific features: bare `NUMBER`, `DATE` with time, `TIMESTAMP WITH TIME ZONE`, JSON in a CLOB, `CHAR` padding, a virtual column, interval partitioning, a materialized view. |
| `sources/oracle/docker/init/02-medallion.sql` | Bronze, silver and gold tables, 4 PL/SQL procedures and the `NIGHTLY_MEDALLION` scheduler job. Input for the Convert Procedures step. |
| `docker/oracle-mcp/server.py` | MCP tools: `list_schemas`, `list_tables`, `list_views`, `describe_table`, `list_procedures`, `get_source`, `run_select_query`. Connects lazily, once per tool call. |
| `docker/oracle-mcp/sql_guard.py` | Parses each query with sqlglot (Oracle dialect), rejects anything that is not a single SELECT or WITH statement, and caps rows with `FETCH FIRST n ROWS ONLY`. The server also runs every statement inside `SET TRANSACTION READ ONLY`. |
| `docker/migration-runner/migrationkit/sources/oracle.py` | `OracleSource` for `migrationkit`. Integral `NUMBER` values come back as `int`, other numbers as `Decimal`. Lists schemas for the dashboard's database dropdown. |
| `librechat/sources/oracle-instructions.md` | Oracle system prompt: type mapping, Python value types, Oracle behaviours that break naive migrations. |
| `sources/oracle/prompts/` | Step prompts 01 to 06, plus `03b-convert-procedures.md`. |
| `tests/test_oracle_sql_guard.py` | Guard unit tests. |

Oracle behaviours the agent is told to handle (details in the instructions file):

- `''` is `NULL` in Oracle.
- `TIMESTAMP WITH TIME ZONE` columns that hold region names raise `DPY-3022` in python-oracledb. Select them as `SYS_EXTRACT_UTC(col)`.
- JSON columns arrive as Python `dict` / `list`.
- Oracle reports unquoted identifiers in upper case. `migrationkit` lowercases row keys.
- Oracle materialized views show up as container tables. Rebuild them as ClickHouse materialized views; don't copy them as plain tables.

To point at a real Oracle database instead of the bundled one, set `ORACLE_HOST`, `ORACLE_PORT`, `ORACLE_SERVICE`, `ORACLE_USER`, `ORACLE_PASSWORD` and `ORACLE_SCHEMA` in `.env`. Use a read-only user, and grant it `SELECT` on `V_$SQL` and `V_$SESSION` so the benchmark step can read server-side timings.

## Convert Procedures step

This is an optional step. The dashboard shows its tile only for sources that ship `sources/<id>/prompts/03b-convert-procedures.md`, which today means Oracle only. It runs after Validate.

Wiring, if you add another optional step:

- `docker/migration-dashboard/src/types.ts`: add the id to `StepId` and a step entry with `optional: true`.
- `docker/migration-runner/migrationkit/api.py`: map the step id to its prompt file name.

The prompt has the agent inventory procedures with `list_procedures` and `get_source`, then map each one to a ClickHouse pattern:

- Insert-time cleansing or a `MERGE` upsert becomes a materialized view into a `ReplacingMergeTree` table.
- A scheduled `DELETE` + `INSERT` rebuild becomes a refreshable materialized view (`REFRESH EVERY ...`).
- Scheduler jobs and run logs become refresh schedules, observed through `system.view_refreshes`.

Two ClickHouse behaviours broke the first attempts and are now written into the prompt:

- A `SELECT` alias hides the source column of the same name, including in `WHERE`. Alias the source table and qualify its columns.
- `ReplacingMergeTree` keeps old row versions until a merge. Read with `FINAL` and run `OPTIMIZE TABLE ... FINAL` before comparing counts with Oracle.

## Dashboard changes

- `SetupRail.tsx` and `app-styles.css` were rewritten for the new look; step descriptions use plain language.
- Conversation handling (`api.py` `POST /api/sources/{src}/conversation`, `src/lib/librechat.ts`): upstream pre-created an empty LibreChat conversation for each source. LibreChat v0.8.5 shows an endless spinner on a conversation with no messages, so the API now returns the latest conversation that has messages, or `null`. On `null`, the dashboard writes LibreChat's `agent_id__0` and `lastConversationSetup_0` localStorage keys and opens `/c/new` with the right agent selected.
- `migration-runner` runs with `TZ=UTC`. Without it, `clickhouse-connect` shifts naive source timestamps by the container's local zone.
- Both `mcp-clickhouse` services set `CLICKHOUSE_MCP_ALLOWED_HOSTS`, which `mcp-clickhouse` needs when it binds to all interfaces.

## Agent instructions

The system prompt for each agent is `librechat/clickhouse-cloud-instructions.md` (shared target rules) plus `librechat/sources/<id>-instructions.md`, assembled by `scripts/build-instructions.sh` into `librechat/librechat.yaml`. `scripts/build-librechat-runtime.sh` then drops the MCP servers of inactive compose profiles into `librechat.runtime.yaml`. After editing instructions:

```bash
bash scripts/build-instructions.sh
make reset-agent
```

Rules the fork added to the shared instructions, each from a failure seen in testing:

- Each migration gets its own target database. The agent checks it is empty of foreign tables before the first `CREATE`.
- DDL runs one statement at a time in dependency order (database, tables, MV target tables, MVs, views), then the agent checks `system.tables` and `system.columns` against its plan.
- Data moves only through `migrationkit.Migrator`. `m.run()` sits at the top level of the script, and the full script text is passed to `run_python_background`. Scripts launched via `runpy`, `exec` or `import` skipped the migration while the dashboard showed "running" forever.
- MV target tables use readable column types (`SummingMergeTree` or `SimpleAggregateFunction`) unless the aggregate needs `-State`, in which case a finalizing view sits next to it.
- Each rewritten query is saved as a view.

## Tests

```bash
pip install -r tests/requirements.txt
python3 -m pytest tests -v
```

The tests cover the Oracle and Databricks SQL guards, the Databricks source and the Databricks workload parser. Nothing tests the dashboard, the prompts or a full migration; that is checked by running the steps in the dashboard.

## Known gaps

- No `sources/oracle/GUIDE.md`. The README links to the prompts folder instead.
- The Oracle source is only tested against Oracle Free with the bundled seed. Large tables, real grants and `NUMBER` precision edge cases on client data are untested.
- No CI. A GitHub Actions job running `pytest tests` and `npm run build` for the dashboard would catch most regressions.
- The committed `docker/migration-dashboard/dist/` and `tsconfig.tsbuildinfo` are stale build output from upstream and can be deleted.
- Before going further, decide whether to build the v2 spec (its own agent loop, typed tools instead of `run_python`, no LibreChat) or keep extending v1. The spec lists milestones M0 to M6; M2 is the minimum bar for client data.

## Repo rules

- The GitHub repo is public. Never commit `.env`, `secrets/` or client material. `.gitignore` covers `.env*`, `secrets/*` and `docker-compose.override.yml`; check `git status` before every commit anyway.
- Keep the upstream Apache 2.0 attribution in the README.
