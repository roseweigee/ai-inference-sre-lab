#!/usr/bin/env bash
# Does OpenMP spin-waiting eat the CFS quota?  KMP_BLOCKTIME experiment on the CPU Manager static setup.
#
# Background (docs/labs/AMD-EPYC-CPU-TUNING.zh-TW.md §5): under load, ~11% of the node's CPU time was
# libiomp5's kmp_flag_64::wait. After finishing its share of a parallel region an Intel OpenMP thread keeps
# spinning for KMP_BLOCKTIME milliseconds before it sleeps. vLLM's CPU backend sets KMP_BLOCKTIME=5 itself
# (checked in /proc/<worker>/environ). Spinning is CPU time, so inside a cgroup it is charged to the quota.
#
#   A  as deployed: vLLM's own KMP_BLOCKTIME=5
#   B  KMP_BLOCKTIME=0: a thread with nothing to do sleeps at once (costs a wake-up on the next region)
#   A2 back to A: if A and A2 differ a lot, the node drifted and B cannot be trusted
#
# Hypothesis: B lowers throttling. Whether throughput goes up is the real question: sleeping threads take
# longer to wake up, and decode steps are short, so B could also be slower. Either result is worth writing up.
#
# Usage:  ./bench/experiments-blocktime.sh                 # A B A2, 400 requests each at c=8 (~4 min each)
#         REQS=800 ./bench/experiments-blocktime.sh        # longer, closer to the 8-minute runs
#         PROFILE=1 ./bench/experiments-blocktime.sh       # also perf-profile phase B (make profile-load)
# Results: bench/results/blocktime.csv and blocktime-meta.csv
set -euo pipefail
cd "$(dirname "$0")/.."
source bench/lib.sh

CONC=${CONC:-8}
REQS=${REQS:-400}
OUT=bench/results/blocktime.csv
META=bench/results/blocktime-meta.csv

worker_env() {  # KMP_* and OMP_NUM_THREADS as the VLLM::Worker process actually sees them
  # shellcheck disable=SC2016  # expanded inside the pod, not here
  kubectl -n "$NS" exec "$(pod_name)" -- sh -c '
    for d in /proc/[0-9]*; do
      [ "$(cat $d/comm 2>/dev/null)" = "VLLM::Worker" ] || continue
      tr "\0" "\n" < $d/environ | grep -E "^KMP_BLOCKTIME|^OMP_NUM_THREADS" | tr "\n" " "
    done'
}

env_index() {  # position of KMP_BLOCKTIME in the isvc env list, empty if absent
  kubectl -n "$NS" get isvc "$ISVC" -o json | python3 -c '
import json, sys
env = json.load(sys.stdin)["spec"]["predictor"]["containers"][0].get("env", [])
print(next((i for i, e in enumerate(env) if e.get("name") == "KMP_BLOCKTIME"), ""))'
}

set_blocktime() {  # value | "" (remove, i.e. let vLLM choose)
  local idx
  idx=$(env_index)
  if [ -n "$idx" ]; then
    kubectl -n "$NS" patch isvc "$ISVC" --type=json \
      -p "[{\"op\":\"remove\",\"path\":\"/spec/predictor/containers/0/env/$idx\"}]" >/dev/null
  fi
  if [ -n "$1" ]; then
    kubectl -n "$NS" patch isvc "$ISVC" --type=json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/predictor/containers/0/env/-\",\"value\":{\"name\":\"KMP_BLOCKTIME\",\"value\":\"$1\"}}]" >/dev/null
  fi
}

phase() {  # label blocktime
  local label=$1 bt=$2 seen
  log "=== phase $label: KMP_BLOCKTIME=${bt:-vLLM default}"
  if [ "${bt:-default}" != "$(cat /tmp/blocktime-current 2>/dev/null || echo default)" ]; then
    set_blocktime "$bt"
    wait_rollout
    echo "${bt:-default}" > /tmp/blocktime-current
  fi
  seen=$(worker_env)
  log "VLLM::Worker sees: $seen"
  if [ -n "$bt" ] && ! grep -q "KMP_BLOCKTIME=$bt " <<<"$seen "; then
    log "vLLM overrode KMP_BLOCKTIME (wanted $bt). Stopping: this phase would measure the wrong thing."
    exit 1
  fi
  measure "blocktime-$label" "$CONC" "$REQS" "$OUT" "$META" "static,guaranteed6,auto,$seen"
}

log "vLLM now: $(cpuset_info)   (qos|cpus_allowed|omp cores)"
if ! cpuset_info | grep -q '^Guaranteed|'; then
  log "expected the CPU Manager static + Guaranteed setup (§4). Run PHASES=static ./bench/grafana-sustained.sh first,"
  log "or edit this check if you mean to run the experiment on another setup."
  exit 1
fi
rm -f /tmp/blocktime-current
if [ -n "$(env_index)" ]; then set_blocktime ""; wait_rollout; fi   # start from vLLM's own value

phase A ""
phase B 0
if [ "${PROFILE:-0}" = 1 ]; then
  log "profiling phase B under load"
  ./bench/profile-under-load.sh
fi
phase A2 ""

echo
column -t -s'|' "$META"
log "done. Results: $OUT and $META. Remember: make aws-destroy (answer yes)."
