## Oracle Source — Migration Instructions

This section applies when the SOURCE database is Oracle.

---

Never assume table names, column types, or that any Oracle feature is or
is not in use. Discover the schema at runtime via the `oracle-source` MCP.

**Use `oracle-source` (not `migration-runner`) for ALL schema discovery
and read-only inspection.** Its tools: `list_schemas`, `list_tables`,
`list_views`, `describe_table`, `run_select_query`. `migration-runner` is
only for data movement (`migrationkit`) once the schema is understood.

`run_select_query` takes **Oracle SQL**: `FETCH FIRST n ROWS ONLY` (not
`LIMIT`), `FROM dual`, `NVL`, `TO_CHAR`, `JSON_VALUE`. Only one SELECT /
WITH statement per call; no trailing semicolon needed. Unqualified names
resolve to the connecting user's schema.

In Oracle a **schema** (= user) is the unit the dashboard calls "database".

---

## Type mapping

| Oracle | ClickHouse | Notes |
|---|---|---|
| `NUMBER(p,0)`, p ≤ 2 / 4 / 9 / 18 | `Int8` / `Int16` / `Int32` / `Int64` (or `UInt*` if never negative) | Check `MIN()` before choosing unsigned |
| `NUMBER(p,0)`, p > 18 | `Int128` / `Decimal(p,0)` | |
| `NUMBER(p,s)` | `Decimal(p,s)` | Money — never `Float64` |
| `NUMBER` (no precision) | decide from data: `SELECT MIN(c), MAX(c), COUNT(*) - COUNT(CASE WHEN c = TRUNC(c) THEN 1 END)` → integers → `Int64`, else `Decimal(38,s)` | Arrives in Python as `Decimal` |
| `FLOAT`, `BINARY_DOUBLE` | `Float64` | |
| `BINARY_FLOAT` | `Float32` | |
| `VARCHAR2`, `NVARCHAR2` | `String` (`LowCardinality(String)` if < ~10k distinct) | |
| `CHAR(n)`, `NCHAR(n)` | `LowCardinality(String)` / `String` | Values are **blank-padded** — `TRIM` in the step-2 source query |
| `CLOB`, `NCLOB` | `String` | |
| `CLOB` with `IS JSON` check, or `JSON` type | `JSON` (or typed columns for hot keys) | |
| `BLOB`, `RAW` | `String` | Binary-safe in ClickHouse |
| `DATE` | `DateTime` | Oracle `DATE` **always has a time part**. Use `Date` / `Date32` only if `COUNT(*) WHERE c <> TRUNC(c)` is 0 |
| `TIMESTAMP(n)` | `DateTime64(n)` | |
| `TIMESTAMP(n) WITH TIME ZONE` | `DateTime64(n, 'UTC')` | Use `SYS_EXTRACT_UTC(c)` in the source query |
| `TIMESTAMP WITH LOCAL TIME ZONE` | `DateTime64(n, 'UTC')` | |
| `INTERVAL …` | `Int64` seconds | Explain the convention |
| Virtual column | `MATERIALIZED expr` or `ALIAS expr` | Exclude it from the step-2 `SELECT` if the target computes it |
| `ROWID`, `XMLTYPE`, `SDO_GEOMETRY` | `String` | Flag to the partner |

ClickHouse `Date` covers 1970–2149 and `DateTime` 1970–2106; `Date32` /
`DateTime64` cover 1900–2299. Check `MIN()` / `MAX()` of every date column
— Oracle allows year 1 to 9999.

### Python value types (what `migrationkit` hands a `transform=`)

| Oracle | Python |
|---|---|
| `NUMBER(p,0)` | `int` |
| `NUMBER(p,s)`, s > 0 | `decimal.Decimal` |
| bare `NUMBER` | `int` if the value is integral, else `Decimal` |
| `DATE`, `TIMESTAMP` | `datetime` (`.date()` for a ClickHouse `Date` column) |
| `TIMESTAMP WITH TIME ZONE` | `datetime`, offset dropped — select `SYS_EXTRACT_UTC(col)` |
| `CHAR(n)` | `str`, blank-padded — `TRIM` in the source query |
| `VARCHAR2`, `CLOB` | `str` |
| JSON CLOB / `JSON` | `dict` / `list` |

---

## Oracle semantics that bite

- **`''` is `NULL` in Oracle.** A `VARCHAR2` column with empty strings in
  the app is all NULLs in the database. Declare `Nullable(String)` or map
  `None → ''` with a `transform=` and say which you chose.
- **Partitioning ≠ ClickHouse partitioning.** Oracle range/interval
  partitions are for pruning and ILM; ClickHouse `PARTITION BY` should be
  coarse (usually `toYYYYMM` or none at this size). The sort key — not the
  partition key — drives query speed.
- **Indexes are a hint, not a design.** B-tree indexes show what the app
  filters on; the ClickHouse `ORDER BY` comes from the analytical queries.
- **Materialized views**: `list_tables` shows their container tables
  (`is_mview = 'Y'`). Don't migrate the container as a plain table —
  recreate it as a ClickHouse materialized view (or refreshable MV for a
  `REFRESH COMPLETE` one) over the migrated base tables.
- **`DPY-3022: named time zones are not supported`** — a
  `TIMESTAMP WITH TIME ZONE` column holds region names (`Asia/Jakarta`).
  Select it as `SYS_EXTRACT_UTC(col)` (or `TO_CHAR(col, …)`), in both
  `run_select_query` and the step-2 source query; `SELECT *` will fail.
- **JSON columns arrive parsed** — a CLOB with an `IS JSON` check (or the
  `JSON` type) comes back as a Python `dict`/`list`. Pass it through for a
  ClickHouse `JSON` target; `json.dumps(...)` it in a `transform=` for a
  `String` target.
- **Upper-case identifiers.** Oracle reports unquoted names in UPPER case;
  use lowercase in ClickHouse. `migrationkit` lowercases row keys.

---

## Stored procedures (PL/SQL)

ClickHouse has no stored procedures. Use `list_procedures(schema)` (code
objects, table dependencies, `DBMS_SCHEDULER` jobs) and `get_source(schema,
name)` to read them, then convert what they **do** — only in the Convert Procedures step (step 4):

- insert-time cleansing / `MERGE` upsert → `ReplacingMergeTree` + materialized view
- scheduled `DELETE` + `INSERT` rebuild → refreshable materialized view
- orchestration, run logs, rollback → refresh schedules, `system.view_refreshes`

Two ClickHouse behaviours that differ from Oracle and break naive ports:

- A `SELECT` alias hides the source column of the same name, also in
  `WHERE`. Alias the source table and qualify its columns (`r.amount`).
- `ReplacingMergeTree` holds old row versions until a merge: read it with
  `FINAL`, and `OPTIMIZE TABLE … FINAL` before comparing row counts.
