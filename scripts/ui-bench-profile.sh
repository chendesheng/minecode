#!/usr/bin/env sh
# Build ui-bench in ReleaseFast and profile one scenario with macOS `sample`
# (or Linux `perf`).
#
#   scripts/ui-bench-profile.sh <scenario> [seconds] [iterations]
#
# Example:
#   scripts/ui-bench-profile.sh dom_ops 3 200
set -eu

if [ $# -lt 1 ]; then
    echo "usage: $0 <scenario> [seconds] [iterations]" >&2
    exit 2
fi

scenario=$1
seconds=${2:-3}
iterations=${3:-200}

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$root/.zig-cache}"
cd "$root/ui"

zig build bench -Doptimize=ReleaseFast -Dbench-args="--only calibration --runs 1 --iterations 1" >/dev/null

# Pick the most recently built ui-bench binary in .zig-cache (older builds may
# remain cached alongside the latest artifact).
bin=$(find "$ZIG_LOCAL_CACHE_DIR/o" -name ui-bench -type f -perm -111 -print0 | xargs -0 ls -t 2>/dev/null | head -n 1)
if [ -z "$bin" ]; then
    echo "ui-bench-profile: could not locate compiled ui-bench binary" >&2
    exit 1
fi

sample_secs=$((seconds > 1 ? seconds - 1 : 1))
echo "=== Profiling scenario=$scenario seconds=$seconds iterations=$iterations ==="

if command -v sample >/dev/null 2>&1; then
    "$bin" --profile "$scenario" --seconds "$seconds" --iterations "$iterations" >/dev/null &
    pid=$!
    sleep 0.2
    sample "$pid" "$sample_secs" 1 2>&1 | awk '/Sort by top of stack/,0' | head -n 35
    wait "$pid" 2>/dev/null || true
elif command -v perf >/dev/null 2>&1; then
    perf record -F 999 -g -- "$bin" --profile "$scenario" --seconds "$seconds" --iterations "$iterations" >/dev/null
    perf report --stdio --no-children --sort=symbol | head -n 40
else
    echo "ui-bench-profile: neither 'sample' nor 'perf' found on PATH" >&2
    exit 1
fi
