# SearchBench / Altertable

Hosted Altertable: DuckDB over Parquet, with a Tantivy full-text index
(`TNVYX`) on `body`. The adapter follows the same HTTP API as the ClickBench
Altertable scripts (`POST /upload`, `POST /query`, `GET /query/{id}`).

There is no local server. `./start` and `./stop` only toggle a flag so the
driver's between-query restart cycle does not sit for 60 seconds waiting for
a remote warehouse to "stop". That cycle does not drop Altertable's cache.

## Run

The catalog must already exist. `./load` overwrites `${ALTERTABLE_TABLE}`.

```bash
export ALTERTABLE_USERNAME=... ALTERTABLE_PASSWORD=...
export ALTERTABLE_CATALOG=searchbench   # default

# Smoke
SEARCHBENCH_DATA_DIR=/path/to/data SEARCHBENCH_DATASET=otel_logs_1m ./benchmark.sh --index

# Full
SEARCHBENCH_DATA_DIR=/path/to/data ./benchmark.sh --index
# -> results/altertable_otel_logs_1b.json
```

`--index` downloads the corpus, uploads `part_*.parquet`, builds the index,
then runs the 92 queries. Omit it to query a table that is already loaded.

`./watch-load` in a second terminal prints how many data files still lack a
sidecar while `./load` is building the index.

Prerequisites: `curl`, `jq`, Bash 4+. Optional: `python3` with `pyarrow`, so
`./load` can check the uploaded row count against the local parquet footers.

## Env

| Var                                           | Default                     | Meaning                                               |
| --------------------------------------------- | --------------------------- | ----------------------------------------------------- |
| `ALTERTABLE_USERNAME` / `ALTERTABLE_PASSWORD` | —                           | lakehouse basic-auth credentials (required)           |
| `ALTERTABLE_API_URL`                          | `https://api.altertable.ai` | API origin                                            |
| `ALTERTABLE_CATALOG`                          | `searchbench`               | existing catalog                                      |
| `ALTERTABLE_SCHEMA`                           | `main`                      | schema                                                |
| `ALTERTABLE_TABLE`                            | `otel_logs`                 | table overwritten by `./load`                         |
| `ALTERTABLE_COMPUTE_SIZE`                     | `L`                         | worker size (`XS` `S` `M` `L` `XL` `AUTO`)            |
| `ALTERTABLE_INDEX_MEMORY_MB`                  | `2048`                      | Tantivy writer budget (15–4293), stored on the index  |
| `ALTERTABLE_BUILD_BATCH`                      | `4`                         | sidecars built per `ducklake_search_build_index` call |
| `SEARCHBENCH_DATA_DIR`                        | —                           | corpus root (required)                                |

## Load

The first parquet file is uploaded with `mode=overwrite`; further parts use
`mode=append`. Upload keeps the parquet types. The three attribute columns
arrive as `MAP(VARCHAR, VARCHAR)`; `./load` then rewrites the table so
`ResourceAttributes`, `ScopeAttributes`, and `LogAttributes` are object
`VARIANT`s (attribute name to string). A direct `::VARIANT` cast is not that
shape — it would store an array of `{key, value}` structs, and DuckLake cannot
`ALTER` a map column to `VARIANT`. Other columns stay as inferred:
`Timestamp` and `TimestampTime` are `TIMESTAMPTZ`, `TraceFlags` and
`SeverityNumber` are `UTINYINT`, and the remaining fields are `VARCHAR`.

Then `OPTIMIZE TABLE <catalog>.<schema>.otel_logs FULL` compacts the table into
its final file layout, before the index, since sidecars are per data file.
Then:

```sql
CREATE INDEX otel_logs_fts ON <catalog>.<schema>.otel_logs
  USING TNVYX (body)
  WITH (tokenizer='default', postings='freqs_positions', fieldnorms=1, populate=0);
```

`tokenizer='default'` is Tantivy's simple tokenizer: split on
non-alphanumeric, lowercase, no stemming, no stopword list. That is the same
token model as the other adapters' split-on-non-alpha indexes. Positions are
stored so phrases and proximity work, and field norms stay on so `score` is
length-normalized BM25.

`populate=0` registers the index without building sidecars. `./load` then
loops `ducklake_search_build_index` until nothing is pending, so the driver's
`load_time` includes the index build.

## Queries

`queries.sql` is the SereneDB Q01–Q92 set in DuckDB SQL. A pure search
count reads `ducklake_fts` or `ducklake_rxs` directly, so it never opens the
Parquet row. `Body @@ '…'` stays for predicates mixed with a column filter,
and for the joins: the Tantivy parser (explicit `AND` / `OR` / `NOT`, quoted
phrases, `"failed order"~2` for proximity). Prefix is a token regex
(`Body ~ 'charg.*'`), because the query tokenizer splits on `*` and `charg*`
is the term `charg`, which is not in the index. Fuzzy counts pass
`fuzzy_distance` to `ducklake_fts` (Tantivy Levenshtein, so a transposition
costs 2, not 1). Top-k is `ORDER BY score DESC LIMIT 100`, which the planner
turns into `DUCKLAKE_SEARCH_FETCH`. Trace joins hash two `DISTINCT TraceId`
sets instead of a correlated `EXISTS`.

## Timing and size

`./query` reports the server's `duration_ms` (seconds) on its last stderr
line, same as the ClickBench adapter. If that log row is not ready it falls
back to the HTTP round trip. `./data-size` is Parquet bytes from
`ducklake_table_info` plus sidecar bytes from `ducklake_search_indexes`.
