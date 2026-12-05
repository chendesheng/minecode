#!/usr/bin/env sh
# Record the committed TextMate benchmark baseline from the current checkout.
#
#   scripts/textmate-bench-baseline.sh [output-file]
#
# The default output is `textmate/benchmark/baseline.jsonl`. The runner is
# ReleaseFast with allocation counting and `--no-fonts` (matching the terminal
# host), so the file carries timing medians, general heap allocations,
# persistent state allocations, and exact tokenization checksums. CI records
# the committed baseline on ubuntu-24.04; do not overwrite the committed file
# from an arbitrary developer machine without re-recording on CI.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$root/.zig-cache}"
out=${1:-"$root/textmate/benchmark/baseline.jsonl"}

case "$out" in
    *" "*) echo "output path must not contain spaces: $out" >&2; exit 2 ;;
esac
case "$out" in
    /*) ;;
    *) out="$root/$out" ;;
esac

cd "$root/textmate"
echo "textmate-bench-baseline: recording ${out}" >&2
zig build bench -Doptimize=ReleaseFast -- \
    --runs 3 --no-fonts --write-baseline "$out" >/dev/null

count=$(grep -c '^{' "$out" || true)
if [ "$count" -eq 0 ]; then
    echo "textmate-bench-baseline: no measurements written to $out" >&2
    exit 1
fi
echo "textmate-bench-baseline: wrote $count measurement(s) to $out" >&2
