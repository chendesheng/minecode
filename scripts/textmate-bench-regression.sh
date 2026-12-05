#!/usr/bin/env sh
# Compare the current TextMate benchmarks with the committed baseline.
#
#   scripts/textmate-bench-regression.sh [baseline-file] [output-directory]
#
# Defaults are `textmate/benchmark/baseline.jsonl` and
# `zig-out/textmate-bench-regression`. The exit status is non-zero on a
# regression or checksum mismatch. `report.md`, `measurements.jsonl` and
# `stderr.txt` are written before the check fails, so CI can publish them.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$root/.zig-cache}"
baseline=${1:-"$root/textmate/benchmark/baseline.jsonl"}
out=${2:-"$root/zig-out/textmate-bench-regression"}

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
    message="committed TextMate benchmark baseline missing: $baseline. Run the Benchmark baseline workflow and commit textmate/benchmark/baseline.jsonl."
    echo "$message" >&2
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::error title=TextMate benchmark baseline missing::$message"
    fi
    exit 1
fi

mkdir -p "$out"
cd "$root/textmate"
echo "textmate-bench-regression: comparing against $baseline" >&2

status=0
zig build bench -Doptimize=ReleaseFast -- \
    --runs 3 --no-fonts --json --baseline "$baseline" --check \
    --max-regression 50 --max-alloc-regression 5 --regression-floor-us 500 \
    --report "$out/report.md" \
    >"$out/measurements.jsonl" 2>"$out/stderr.txt" || status=$?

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
        echo "::error title=TextMate benchmark regression::$details"
    fi
    echo "textmate-bench-regression: FAILED; see $out/report.md" >&2
    exit 1
fi

echo "textmate-bench-regression: PASS"
