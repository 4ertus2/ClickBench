#!/usr/bin/env bash
set -euo pipefail

# Self-locating: resolve this script's real path so the skill dir is found no
# matter how/where it is invoked (symlink, relative path, moved skill folder).
SCRIPT_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
    SCRIPT_PATH="$(readlink -f "$SCRIPT_PATH")"
fi
SKILL_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
DATA_DIR="${DATA_DIR:-$HOME/data}"
BENCH_DIR="${CLICKBENCH_DIR:-$HOME/src/ClickBench}"
TRIES="${TRIES:-3}"
COLD=0

RESULT_OUT=""
RESULT_TIMING=""

usage() {
    cat <<'EOF'
Usage: bench.sh <engine> [options]

  engine: clickhouse | duckdb | both

Options:
  --query "SQL"     run a single SQL query instead of the full sweep
  --queries FILE    run each non-empty line of FILE (one SQL statement per line)
                    [single-engine mode]
  --queries-ch FILE  --queries-dd FILE
                    custom per-engine query files, aligned line-by-line
                    [both mode only]
  --tries N         repeat each query N times (default: 3)
  --cold            flush the OS page cache before each query's first try;
                    reports cold = first try, warm = best of the rest
  --show-results    also print each query's result rows

Environment:
  DATA_DIR          dir containing hits.parquet          (default: $HOME/data)
  CLICKBENCH_DIR    ClickBench checkout root             (default: $HOME/src/ClickBench)
  TRIES             repeat count, same as --tries
  FLUSH_CACHES_CMD  custom command run before a cold try; must sync + drop
                    page cache, e.g.
                    "sync; echo 3 | sudo tee /proc/sys/vm/drop_caches"

Cold semantics (mirrors ClickBench's own harness): the first try of each query
runs right after the page cache is dropped, so it pays cold disk reads; the
remaining tries are warm. ClickBench reports cold = timings[0] and
warm = min(timings[1..2]) — this script does the same for --tries >= 2.

Examples:
  bench.sh clickhouse --query "SELECT COUNT(*) FROM hits"
  bench.sh both --cold --tries 3
  bench.sh duckdb --queries my_queries.sql --tries 5 --show-results
EOF
    exit 1
}

# ClickBench's cold cycle for embedded CLI engines: sync, then drop the OS
# page cache so the first try re-reads the parquet from disk. Requires root.
# Honor a user-supplied FLUSH_CACHES_CMD first; otherwise try a direct write
# (root) or passwordless sudo.
cold_probe() {
    if [ -n "${FLUSH_CACHES_CMD:-}" ]; then return 0; fi
    [ "$(id -u)" = 0 ] && return 0
    if sudo -n true >/dev/null 2>&1; then return 0; fi
    echo "ERROR: --cold needs page-cache flushing but drop_caches is not writable." >&2
    echo "ERROR: run as root, configure passwordless sudo, or set FLUSH_CACHES_CMD" >&2
    echo "ERROR: (e.g. FLUSH_CACHES_CMD=\"sync; echo 3 | sudo tee /proc/sys/vm/drop_caches\")." >&2
    return 1
}

flush_caches() {
    if [ -n "${FLUSH_CACHES_CMD:-}" ]; then
        eval "$FLUSH_CACHES_CMD"
        return 0
    fi
    if [ "$(id -u)" = 0 ]; then
        sync
        echo 3 > /proc/sys/vm/drop_caches
        return 0
    fi
    sync
    sudo -n sh -c 'echo 3 > /proc/sys/vm/drop_caches'
}

# measure <engine> <sql>
# Sets RESULT_OUT (query result rows) and RESULT_TIMING (seconds as float).
# Returns non-zero on query failure (error text on stderr).
measure() {
    local engine="$1" query="$2" errf
    errf="$(mktemp)"
    RESULT_OUT=""
    RESULT_TIMING=""
    case "$engine" in
        clickhouse)
            if ! RESULT_OUT="$(cd "$DATA_DIR" && clickhouse-local --time --format=Pretty --query="$(cat "$SKILL_DIR/create-clickhouse.sql") $query" 2>"$errf" </dev/null)"; then
                sed 's/^/ERROR: /' "$errf" >&2
                rm -f "$errf"
                return 1
            fi
            # clickhouse-local --time prints elapsed seconds to stderr; the
            # DDL + query can emit several numeric lines, the last is the total.
            RESULT_TIMING="$(grep -E '^[0-9]+(\.[0-9]+)?$' "$errf" | tail -n1 || true)"
            ;;
        duckdb)
            if ! RESULT_OUT="$(cd "$DATA_DIR" && duckdb -f "$SKILL_DIR/create-duckdb.sql" -c "SET parquet_metadata_cache=true" -c ".timer on" -c "$query" 2>"$errf" </dev/null)"; then
                sed 's/^/ERROR: /' "$errf" >&2
                rm -f "$errf"
                return 1
            fi
            RESULT_TIMING="$(printf '%s\n' "$RESULT_OUT" | grep 'Run Time' | tail -n1 | awk '{print $5}' || true)"
            RESULT_OUT="$(printf '%s\n' "$RESULT_OUT" | grep -v 'Run Time')"
            ;;
    esac
    rm -f "$errf"
}

min() {
    local a="$1" b="$2"
    if [ -z "$a" ]; then
        printf '%s\n' "$b"
    else
        awk -v x="$a" -v y="$b" 'BEGIN{print (x<y)?x:y}'
    fi
}

# min of the numeric args; ignores empty/ERROR/null. Empty output if none.
min_nums() {
    local m="" t
    for t in "$@"; do
        case "$t" in
            ''|ERROR|null) continue ;;
            *) m="$(min "$m" "$t")" ;;
        esac
    done
    printf '%s\n' "$m"
}

short() {
    printf '%s\n' "$1" | cut -c1-52
}

queries_for() {
    case "$1" in
        clickhouse) echo "$BENCH_DIR/clickhouse-parquet/queries.sql" ;;
        duckdb) echo "$BENCH_DIR/duckdb-parquet/queries.sql" ;;
    esac
}

run_engine() {
    local engine="$1" qfile="$2" show="$3"
    local q n i errs=0 cold warm
    local -a ts
    n=0
    if [ "$COLD" = 1 ]; then
        printf '%-4s %10s %10s  %s\n' '#' 'cold(s)' 'warm(s)' 'query'
    else
        printf '%-4s %10s  %s\n' '#' 'best(s)' 'query'
    fi
    while IFS= read -r q || [ -n "$q" ]; do
        [ -z "$q" ] && continue
        n=$((n + 1))
        ts=()
        for i in $(seq 1 "$TRIES"); do
            if [ "$COLD" = 1 ] && [ "$i" -eq 1 ]; then
                flush_caches
            fi
            if measure "$engine" "$q"; then
                ts+=("$RESULT_TIMING")
            else
                ts+=(ERROR)
                break
            fi
        done
        if [ "$COLD" = 1 ]; then
            cold="${ts[0]:-ERROR}"
            [ -n "$cold" ] || cold=ERROR
            warm="$(min_nums "${ts[@]:1}")"
            [ -n "$warm" ] || warm='-'
            if [ "$cold" = ERROR ]; then
                errs=$((errs + 1))
                printf '%-4d %10s %10s  %s\n' "$n" ERROR ERROR "$(short "$q")"
            else
                printf '%-4d %10s %10s  %s\n' "$n" "$cold" "$warm" "$(short "$q")"
            fi
        else
            best="$(min_nums "${ts[@]}")"
            if [ -z "$best" ]; then
                errs=$((errs + 1))
                printf '%-4d %10s  %s\n' "$n" ERROR "$(short "$q")"
            else
                printf '%-4d %10s  %s\n' "$n" "$best" "$(short "$q")"
            fi
        fi
        if [ "$show" = 1 ]; then
            printf '%s\n' "$RESULT_OUT" | sed 's/^/    /'
        fi
    done < "$qfile"
    if [ "$COLD" = 1 ]; then
        printf 'engine=%s queries=%d errors=%d (cold=t1, warm=min of t2..t%d)\n' "$engine" "$n" "$errs" "$TRIES"
    else
        printf 'engine=%s queries=%d errors=%d (min of %d)\n' "$engine" "$n" "$errs" "$TRIES"
    fi
}

compare() {
    local chf="$1" dbf="$2"
    local qch qdd n tch tdd i ch_fail dd_fail ratio cold_warm
    local -a cht dd
    [ -f "$chf" ] || { echo "ERROR: $chf not found" >&2; exit 1; }
    [ -f "$dbf" ] || { echo "ERROR: $dbf not found" >&2; exit 1; }
    n=0
    if [ "$COLD" = 1 ]; then
        printf '%-4s %10s %10s %10s %10s %8s  %s\n' '#' 'ch_cold' 'ch_warm' 'dd_cold' 'dd_warm' 'c/d' 'query'
    else
        printf '%-4s %12s %12s %10s  %s\n' '#' 'clickhouse' 'duckdb' 'ch/dd' 'query'
    fi
    while IFS=$'\t' read -r qch qdd || [ -n "$qch" ]; do
        [ -z "$qch" ] && continue
        n=$((n + 1))
        cht=(); dd=(); ch_fail=0; dd_fail=0
        for i in $(seq 1 "$TRIES"); do
            if [ "$COLD" = 1 ] && [ "$i" -eq 1 ]; then flush_caches; fi
            if measure clickhouse "$qch"; then
                cht+=("$RESULT_TIMING")
            else
                ch_fail=1
                break
            fi
        done
        for i in $(seq 1 "$TRIES"); do
            if [ "$COLD" = 1 ] && [ "$i" -eq 1 ]; then flush_caches; fi
            if measure duckdb "$qdd"; then
                dd+=("$RESULT_TIMING")
            else
                dd_fail=1
                break
            fi
        done
        if [ "$COLD" = 1 ]; then
            if [ "$ch_fail" = 1 ] || [ "$dd_fail" = 1 ]; then
                printf '%-4d %10s %10s %10s %10s %8s  %s\n' "$n" \
                    "$([ "$ch_fail" = 1 ] && echo ERROR || echo "${cht[0]:-ERROR}")" \
                    "$([ "$ch_fail" = 1 ] && echo ERROR || { local w; w="$(min_nums "${cht[@]:1}")"; [ -n "$w" ] && echo "$w" || echo '-'; })" \
                    "$([ "$dd_fail" = 1 ] && echo ERROR || echo "${dd[0]:-ERROR}")" \
                    "$([ "$dd_fail" = 1 ] && echo ERROR || { local w; w="$(min_nums "${dd[@]:1}")"; [ -n "$w" ] && echo "$w" || echo '-'; })" \
                    '-' "$(short "$qch")"
            else
                ratio="$(awk -v c="${cht[0]}" -v d="${dd[0]}" 'BEGIN{printf "%.2f", (d>0)?c/d:999}')"
                local wc wd
                wc="$(min_nums "${cht[@]:1}")"; [ -n "$wc" ] || wc='-'
                wd="$(min_nums "${dd[@]:1}")"; [ -n "$wd" ] || wd='-'
                printf '%-4d %10s %10s %10s %10s %8s  %s\n' "$n" "${cht[0]}" "$wc" "${dd[0]}" "$wd" "$ratio" "$(short "$qch")"
            fi
        else
            if [ "$ch_fail" = 1 ] || [ "$dd_fail" = 1 ]; then
                printf '%-4d %12s %12s %10s  %s\n' "$n" "$([ "$ch_fail" = 1 ] && echo ERROR || echo "$(min_nums "${cht[@]}")")" "$([ "$dd_fail" = 1 ] && echo ERROR || echo "$(min_nums "${dd[@]}")")" '-' "$(short "$qch")"
            else
                tch="$(min_nums "${cht[@]}")"
                tdd="$(min_nums "${dd[@]}")"
                ratio="$(awk -v c="$tch" -v d="$tdd" 'BEGIN{printf "%.2f", (d>0)?c/d:999}')"
                printf '%-4d %12s %12s %10s  %s\n' "$n" "$tch" "$tdd" "$ratio" "$(short "$qch")"
            fi
        fi
    done < <(paste -d'\t' "$chf" "$dbf")
    if [ "$COLD" = 1 ]; then
        printf 'c/d = clickhouse_cold / duckdb_cold; <1 = clickhouse faster, >1 = duckdb faster\n'
    else
        printf 'ratio ch/dd: <1 = clickhouse faster, >1 = duckdb faster\n'
    fi
}

main() {
    local engine="" mode="sweep" qfile="" single="" show=0 ch_qfile="" dd_qfile=""

    while [ $# -gt 0 ]; do
        case "$1" in
            clickhouse|duckdb|both) engine="$1" ;;
            --query) shift; single="$1" ;;
            --queries) shift; qfile="$1" ;;
            --queries-ch) shift; ch_qfile="$1" ;;
            --queries-dd) shift; dd_qfile="$1" ;;
            --tries) shift; TRIES="$1" ;;
            --cold) COLD=1 ;;
            --show-results) show=1 ;;
            -h|--help) usage ;;
            *) usage ;;
        esac
        shift
    done

    [ -n "$engine" ] || usage
    [ -f "$DATA_DIR/hits.parquet" ] || { echo "ERROR: $DATA_DIR/hits.parquet not found" >&2; exit 1; }

    if [ "$COLD" = 1 ]; then
        cold_probe || exit 1
    fi

    if [ -n "$single" ]; then
        if [ "$COLD" = 1 ]; then flush_caches; fi
        if [ "$engine" = both ]; then
            if measure clickhouse "$single"; then
                printf '== clickhouse ==\n%s\n' "$RESULT_OUT"
                printf 'time: %ss\n' "${RESULT_TIMING:-ERROR}"
            else
                printf '== clickhouse == ERROR (see above)\n'
            fi
            if [ "$COLD" = 1 ]; then flush_caches; fi
            if measure duckdb "$single"; then
                printf '== duckdb ==\n%s\n' "$RESULT_OUT"
                printf 'time: %ss\n' "${RESULT_TIMING:-ERROR}"
            else
                printf '== duckdb == ERROR (see above)\n'
            fi
        else
            if measure "$engine" "$single"; then
                printf '%s\n' "$RESULT_OUT"
                printf 'time: %ss\n' "${RESULT_TIMING:-ERROR}"
            else
                exit 1
            fi
        fi
        exit 0
    fi

    if [ "$engine" = both ]; then
        compare "${ch_qfile:-$(queries_for clickhouse)}" "${dd_qfile:-$(queries_for duckdb)}"
    else
        [ -n "$qfile" ] || qfile="$(queries_for "$engine")"
        [ -f "$qfile" ] || { echo "ERROR: $qfile not found" >&2; exit 1; }
        run_engine "$engine" "$qfile" "$show"
    fi
}

main "$@"