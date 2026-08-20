---
name: sql-bench
description: Run SQL queries and compare query performance between clickhouse-local and duckdb over the hits.parquet ClickBench dataset. Use when the user mentions clickhouse-local, clickhouse, duckdb, ClickBench, hits.parquet, or asks to benchmark/compare/timing SQL queries on these two engines.
---

# sql-bench

Runs SQL queries through both `clickhouse-local` and `duckdb` (both on PATH) and
measures per-query wall-clock time. Engine-specific schema handling comes from
ClickBench's own per-engine `create.sql` files, so the two engines read the same
`hits.parquet` with the type conversions each engine actually needs.

## Data and paths

- Parquet file: `$HOME/data/hits.parquet` (overridable via `DATA_DIR`).
- ClickBench checkout: `$HOME/src/ClickBench` (overridable via `CLICKBENCH_DIR`).
- The ClickBench queries live in
  `$CLICKBENCH_DIR/{clickhouse,duckdb}-parquet/queries.sql` (43 queries each).
  The two files are nearly identical; duckdb's versions wrap `EventTime` in
  `toDateTime(...)` and use `STRLEN` instead of `length`, because the engines
  disagree on how to interpret the parquet's numeric `EventTime`/`EventDate`.

## Invocation

The runner is `bench.sh`, which lives in this skill's directory — the same
folder as this SKILL.md. In the examples below, `<skill-dir>` is the base
directory of this skill (opencode makes it available whenever the skill is
loaded); resolve `<skill-dir>/bench.sh` to its actual path rather than assuming
any fixed location. `bench.sh` derives its own directory at runtime, so it
works identically wherever the skill folder is installed.

Default query set for a single engine is that engine's ClickBench
`queries.sql`; `both` runs the two files side-by-side (queries are aligned
1:1).

```bash
# Run the full 43-query ClickBench sweep on one engine (warm, min of 3)
<skill-dir>/bench.sh clickhouse
<skill-dir>/bench.sh duckdb

# Head-to-head comparison (per-query table + ch/dd ratio)
<skill-dir>/bench.sh both

# Hot/cold runs, matching ClickBench's own harness
<skill-dir>/bench.sh both --cold
<skill-dir>/bench.sh clickhouse --cold --tries 3

# Single ad-hoc query, both engines
<skill-dir>/bench.sh both --query "SELECT COUNT(*) FROM hits"

# Custom query set, more repetitions, show results
<skill-dir>/bench.sh duckdb --queries my_queries.sql --tries 5 --show-results
```

`bench.sh <engine> --query "..."` echoes the result rows plus `time: <s>`.
Sweep mode prints a `# best(s) query` table (min of `TRIES`, default 3) and a
summary line `engine=... queries=N errors=N`. `both` mode prints
`clickhouse duckdb ch/dd` where ratio `ch/dd` > 1 means duckdb was faster,
< 1 means clickhouse was faster.

## Hot vs cold runs

`--cold` reproduces ClickBench's cold/warm semantics: before each query's
first try it flushes the OS page cache (`sync` + `echo 3 >
/proc/sys/vm/drop_caches`), so try 1 pays cold disk reads; remaining tries run
warm. This mirrors the reference harness exactly — ClickBench's cold cycle for
embedded-CLI engines is `sync; echo 3 | sudo tee /proc/sys/vm/drop_caches`,
then try 1 is cold and `warm = min(tries 2..N)` (see `lib/benchmark-common.sh`
and `gendb/make_result.py`).

- Cold sweep output adds columns: single engine `# cold(s) warm(s) query`;
  `both` prints `ch_cold ch_warm dd_cold dd_warm c/d` where `c/d` is the
  clickhouse-cold/duckdb-cold ratio.
- Cold reports `cold = try 1` and `warm = min(tries 2..N)`. With `--tries 1`,
  warm is `-`.
- Without `--cold` (default), every try is warm and the reported number is the
  min across all tries, as before.

Dropping the page cache needs root. `bench.sh` probes at startup and aborts
`--cold` with a clear message unless one of these holds: you're root, you have
passwordless sudo, or you set `FLUSH_CACHES_CMD` to a command that syncs and
drops the cache (e.g. `sync; echo 3 | sudo tee /proc/sys/vm/drop_caches`).

Environment overrides: `DATA_DIR`, `CLICKBENCH_DIR`, `TRIES`, `FLUSH_CACHES_CMD`.

## Relocating the skill

The skill is path-agnostic — no file references a fixed install path:

- `bench.sh` resolves its own directory at runtime (and follows symlinks), so
  `SKILL_DIR`-relative files (`create-clickhouse.sql`, `create-duckdb.sql`) are
  always found regardless of where the folder lives or how it is invoked.
- `hits.parquet` and the ClickBench checkout are located via the `DATA_DIR` /
  `CLICKBENCH_DIR` env vars, both of which have user-overridable defaults.

The skill folder can therefore sit in any skills location opencode scans, e.g.
the global `~/.config/opencode/skills/sql-bench/` or a project-level
`.opencode/skills/sql-bench/`. To move it, copy the whole `sql-bench/` folder
(the four files must stay together) and restart opencode so the new location is
loaded. For convenience, you can also symlink `bench.sh` onto your PATH (e.g.
`ln -s <skill-dir>/bench.sh ~/.local/bin/sql-bench`) and then call it as
`sql-bench`; the symlink is transparent to path resolution.

## How it works (mirrors ClickBench's own harness)

- **clickhouse-local**: reads the parquet in place via
  `ENGINE = File(Parquet, 'hits.parquet')`. Invocation:
  `clickhouse-local --time --format=Pretty --query="<create.sql> <query>"`
  where `--time` prints elapsed seconds to stderr (last numeric line wins).
- **duckdb**: a one-shot process with the view + macros from `create-duckdb.sql`
  loaded first, then the query with `.timer on`; the `Run Time (s)` line yields
  the seconds.
- Both commands run with `cwd = $DATA_DIR` and stdin redirected from
  `/dev/null`. The stdin redirect is required: otherwise the sweep loop's own
  stdin (the queries file) leaks into `clickhouse-local`, which tries to read it
  as an input table and fails with
  `Pretty file format doesn't support schema inference`.

## Caveats

- Each `duckdb`/`clickhouse-local` run is a fresh process; process startup cost
  is included in every timing.
- With `--cold`, both engines' cold tries read from disk; the warm tries reuse
  the OS page cache (there is no engine-internal parquet cache to persist
  across the per-query processes, so cold-vs-warm is purely pagecache).
