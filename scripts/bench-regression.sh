#!/usr/bin/env sh
# Compare the current UI benchmarks with the committed baseline.
#
#   scripts/bench-regression.sh [baseline-file] [output-directory]
#
# Defaults are `ui/bench/baseline.jsonl` and `zig-out/bench-regression`. The
# exit status is non-zero on a regression. `report.md`, `measurements.jsonl`
# and `stderr.txt` are written before the check fails, so CI can publish them.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$root/.zig-cache}"
baseline=${1:-"$root/ui/bench/baseline.jsonl"}
out=${2:-"$root/zig-out/bench-regression"}

for path in "$baseline" "$out"; do
    case "$path" in
        *" "*) echo "benchmark paths must not contain spaces: $path" >&2; exit 2 ;;
    esac
done
case "$baseline" in
    /*) ;;
    *) baseline="$root/$baseline" ;;
esac
case "$out" in
    /*) ;;
    *) out="$root/$out" ;;
esac

if [ ! -f "$baseline" ]; then
    message="committed UI benchmark baseline missing: $baseline. Run the Benchmark baseline workflow and commit ui/bench/baseline.jsonl."
    echo "$message" >&2
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::error title=UI benchmark baseline missing::$message"
    fi
    exit 1
fi

mkdir -p "$out"
cd "$root/ui"
echo "bench-regression: comparing against $baseline" >&2

status=0
zig build bench -Doptimize=ReleaseFast \
    -Dbench-args="--allocated --runs 7 --iterations 20 --json --baseline $baseline --check --max-regression 50 --max-alloc-regression 5 --regression-floor-us 10 --report $out/report.md" \
    >"$out/measurements.jsonl" 2>"$out/stderr.txt" || status=$?

# Keep the artifact valid JSONL; the runner appends a one-line human summary.
if [ -f "$out/measurements.jsonl" ]; then
    grep '^{' "$out/measurements.jsonl" >"$out/measurements.filtered.jsonl" || true
    mv "$out/measurements.filtered.jsonl" "$out/measurements.jsonl"
fi

cat "$out/stderr.txt" >&2

if [ "$status" -ne 0 ]; then
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        details=$(grep '^benchmark regression:' "$out/stderr.txt" | head -5 | tr '\n' ';' | \
            sed -e 's/;$//' -e 's/%/%25/g')
        if [ -z "$details" ]; then details="see the benchmark report artifact"; fi
        echo "::error title=UI benchmark regression::$details"
    fi
    echo "bench-regression: FAILED; see $out/report.md" >&2
    exit 1
fi

echo "bench-regression: PASS"
