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

# From here on every step is best-effort: a failing report must not throw away the samples we just took.
# Exit code 141 = 128 + 13 (SIGPIPE): a program in a pipe wrote to a reader that had already exited. With
# "set -o pipefail" that one broken pipe fails the whole script, so each step keeps its own stderr log instead.
set +e
LOG="perf-$TS.log"

# Top shared objects and symbols, by share of all samples (what a reviewer reads first).
# --no-inline / no srcline: perf would otherwise call addr2line for every address, slow and fragile on VMs.
perf report -i "perf-$TS.data" --stdio --no-children --no-inline --sort dso --percent-limit 1 -g none \
  > "top-dso-$TS.txt" 2>>"$LOG" || echo "top-dso failed (rc=$?), see $LOG"
perf report -i "perf-$TS.data" --stdio --no-children --no-inline --sort comm,dso,sym --percent-limit 0.5 -g none \
  > "top-symbols-$TS.txt" 2>>"$LOG" || echo "top-symbols failed (rc=$?), see $LOG"

# Flame graph: x = share of samples, y = call stack depth. Brendan Gregg's scripts, fetched once.
# Written to files step by step (not one long pipe) so a failure shows which step broke.
if [ ! -d /opt/FlameGraph ]; then
  git clone --depth 1 https://github.com/brendangregg/FlameGraph /opt/FlameGraph >>"$LOG" 2>&1
fi
if [ -x /opt/FlameGraph/flamegraph.pl ]; then
  perf script -i "perf-$TS.data" --no-inline > "stacks-$TS.txt" 2>>"$LOG" \
    && /opt/FlameGraph/stackcollapse-perf.pl "stacks-$TS.txt" > "folded-$TS.txt" 2>>"$LOG" \
    && /opt/FlameGraph/flamegraph.pl --title "vLLM CPU inference under load ($TS)" "folded-$TS.txt" \
         > "flamegraph-$TS.svg" 2>>"$LOG" \
    || echo "flame graph failed (rc=$?), see $LOG"
  rm -f "stacks-$TS.txt"         # large; folded-*.txt is the compact form and can rebuild the SVG
else
  echo "FlameGraph scripts not available (git clone failed?), see $LOG"
fi
rm -f "perf-$TS.data"            # the reports and the SVG are what we keep
ls -l "$OUT"
exit 0
