#!/usr/bin/env bash
# Cloud VMs often hide some hardware PMU events. Check before claiming anything from them.
set -uo pipefail

echo "## CPU"
lscpu | grep -E 'Model name|Socket|NUMA node|Thread|Core|Hypervisor'
echo
echo "## NUMA"
numactl --hardware 2>/dev/null || echo "numactl not available"
echo
echo "## perf_event_paranoid = $(cat /proc/sys/kernel/perf_event_paranoid)"
echo
echo "## Event availability (<not supported> / <not counted> = unavailable on this VM)"
for ev in cycles instructions cache-references cache-misses branch-misses \
          L1-dcache-load-misses LLC-load-misses stalled-cycles-frontend stalled-cycles-backend; do
  res=$(perf stat -a -e "$ev" -- sleep 1 2>&1 | grep -E "$ev" | head -1)
  if echo "$res" | grep -qE 'not supported|not counted'; then
    echo "  [NO ] $ev"
  else
    echo "  [YES] $ev"
  fi
done
