#!/usr/bin/env bash
# Where does the CPU time go while vLLM is under load?  usage: perf-record.sh <seconds> <out_dir>
#
#   perf record -a -g samples every CPU 99 times a second with the call stack, so the result shows which
#   shared libraries and functions the inference threads spend their time in (oneDNN/AVX-512 kernels doing
#   matrix math, libgomp waiting at OpenMP barriers, Python, the kernel ...). Sampling works on a VM even
#   when hardware counters are hidden, because it uses the software cpu-clock timer.
#   99 Hz rather than 100 avoids sampling in lockstep with timers that fire every 10 ms.
set -euo pipefail
DUR="${1:-30}"
OUT="${2:-/tmp/perf-out}"
mkdir -p "$OUT"
TS=$(date +%Y%m%d-%H%M%S)
cd "$OUT"

perf record -a -g -F 99 -e cpu-clock -o "perf-$TS.data" -- sleep "$DUR" 2>&1 | tail -2

# Top shared objects and symbols, by share of all samples (what a reviewer reads first)
perf report -i "perf-$TS.data" --stdio --no-children --sort dso --percent-limit 1 \
  > "top-dso-$TS.txt" 2>/dev/null
perf report -i "perf-$TS.data" --stdio --no-children --sort comm,dso,sym --percent-limit 0.5 -g none \
  > "top-symbols-$TS.txt" 2>/dev/null

# Flame graph: x = share of samples, y = call stack depth. Brendan Gregg's scripts, fetched once.
if [ ! -d /opt/FlameGraph ]; then
  git clone --depth 1 https://github.com/brendangregg/FlameGraph /opt/FlameGraph >/dev/null 2>&1 || true
fi
if [ -x /opt/FlameGraph/flamegraph.pl ]; then
  perf script -i "perf-$TS.data" 2>/dev/null \
    | /opt/FlameGraph/stackcollapse-perf.pl \
    | /opt/FlameGraph/flamegraph.pl --title "vLLM CPU inference under load ($TS)" > "flamegraph-$TS.svg"
fi
rm -f "perf-$TS.data"          # hundreds of MB; the reports and the SVG are what we keep
echo "Written to $OUT: top-dso-$TS.txt top-symbols-$TS.txt flamegraph-$TS.svg"
