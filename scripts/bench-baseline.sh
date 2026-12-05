#!/usr/bin/env sh
# Record the committed UI benchmark baseline from the current checkout.
#
#   scripts/bench-baseline.sh [output-file]
#
# The default output is `ui/bench/baseline.jsonl`. The runner is ReleaseFast
# with allocation counting, so the file carries both timing medians and
# requested bytes. CI records the committed baseline on ubuntu-24.04; do not
# generate the committed file on an arbitrary developer machine.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$root/.zig-cache}"
out=${1:-"$root/ui/bench/baseline.jsonl"}

case "$out" in
    *" "*) echo "output path must not contain spaces: $out" >&2; exit 2 ;;
esac
case "$out" in
    /*) ;;
    *) out="$root/$out" ;;
esac

cd "$root/ui"
echo "bench-baseline: recording ${out}" >&2
zig build bench -Doptimize=ReleaseFast \
    -Dbench-args="--allocated --runs 7 --iterations 20 --write-baseline $out"

count=$(grep -c '^{' "$out" || true)
if [ "$count" -eq 0 ]; then
    echo "bench-baseline: no measurements written to $out" >&2
    exit 1
fi
echo "bench-baseline: wrote $count measurement(s) to $out" >&2
