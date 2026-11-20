#!/usr/bin/env bash
# System-wide perf stat while load is running.  usage: perf-stat.sh <seconds> <out_dir>
set -euo pipefail
DUR="${1:-60}"
OUT="${2:-/tmp/perf-out}"
mkdir -p "$OUT"
TS=$(date +%Y%m%d-%H%M%S)

# Software events always work; hardware ones only where check-counters.sh said YES
perf stat -a -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,cache-misses \
  -o "$OUT/perf-stat-$TS.txt" -- sleep "$DUR"

# Per-NUMA-node memory usage of the vLLM process (if it runs on this node)
PID=$(pgrep -f vllm.entrypoints | head -1 || true)
if [ -n "$PID" ]; then
  numastat -p "$PID" > "$OUT/numastat-$TS.txt" || true
fi

echo "Written to $OUT"
