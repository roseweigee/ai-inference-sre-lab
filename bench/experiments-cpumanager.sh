#!/usr/bin/env bash
# CPU Manager experiment: does giving vLLM EXCLUSIVE cores protect it from a noisy neighbour?
#
#   A  policy none,   Burstable  (req 4 / limit 6), OMP bound to 0-5, quiet          → baseline
#   B  policy none,   Burstable  (req 4 / limit 6), OMP bound to 0-5, noisy neighbour → cost of sharing
#   C  policy static, Guaranteed (GUAR_CPU cores),  OMP auto,         noisy neighbour → does isolation help?
#   D  policy static, Guaranteed (GUAR_CPU cores),  OMP auto,         quiet          → C vs D = what is left
#
# Background (2026-12-03, AWS m7a.2xlarge): with policy none the container still sees all 8 CPUs.
# vLLM's auto binding started 7 OpenMP threads under a 6-CPU quota and was CFS-throttled ~90% of the
# time; binding to 0-5 recovered +19% throughput. CPU limits cap CPU *time*, not *which* cores.
# With the static policy a Guaranteed pod with integer CPUs gets a real cpuset, so "auto" sees only
# its own cores (vLLM then keeps one of them for itself and starts GUAR_CPU-1 threads).
#
# Results:  bench/results/cpumanager.csv        (tokens/s, p50, p95 per case)
#           bench/results/cpumanager-meta.csv   (QoS, cpuset, OMP cores, throttled share per case)
# Needs:    kubeconfig + ansible inventory for this cluster (switching the policy drains the agent).
# Runtime:  ~45-60 min (two policy switches, four rollouts with model reloads, warm-up + measured runs).
set -euo pipefail
cd "$(dirname "$0")/.."
source bench/lib.sh

CONC=${CONC:-8}
REQS=${REQS:-80}
GUAR_CPU=${GUAR_CPU:-6}           # lower to 5 if the Guaranteed pod stays Pending (other pods' requests)
CASES=${CASES:-A B C D}
OUT=bench/results/cpumanager.csv
META=bench/results/cpumanager-meta.csv
ANSIBLE="ansible-playbook -i ${INVENTORY:-ansible/inventory/hosts.ini}"
export ANSIBLE_CONFIG=ansible/ansible.cfg
current_policy=""

policy() {  # none|static
  [ "$current_policy" = "$1" ] && return
  log "switching kubelet CPU Manager policy to $1 (drains the agent)"
  $ANSIBLE ansible/playbooks/cpu-manager.yml -e cpu_manager_policy="$1"
  current_policy=$1
  wait_platform
}

noise() {  # on|off
  if [ "$1" = on ]; then
    kubectl apply -f bench/noisy-neighbor.yaml >/dev/null
    kubectl -n "$NS" rollout status deploy/noisy-neighbor --timeout=300s >/dev/null
    sleep 20   # stress-ng installs, then spins up
    log "noisy neighbour running"
  else
    kubectl -n "$NS" delete -f bench/noisy-neighbor.yaml --ignore-not-found --wait=true >/dev/null
  fi
}

run_case() {
  case $1 in
    A) policy none;   set_bind_and_resources 0-5  4 6 8Gi 12Gi; wait_rollout; noise off
       measure A-none-burstable-quiet  "$CONC" "$REQS" "$OUT" "$META" "none,req4/lim6,bind0-5,quiet" ;;
    B) policy none;   set_bind_and_resources 0-5  4 6 8Gi 12Gi; wait_rollout; noise on
       measure B-none-burstable-noisy  "$CONC" "$REQS" "$OUT" "$META" "none,req4/lim6,bind0-5,noisy"; noise off ;;
    C) policy static; set_bind_and_resources auto "$GUAR_CPU" "$GUAR_CPU" 12Gi 12Gi; wait_rollout; noise on
       measure C-static-guaranteed-noisy "$CONC" "$REQS" "$OUT" "$META" "static,guaranteed${GUAR_CPU},auto,noisy"; noise off ;;
    D) policy static; set_bind_and_resources auto "$GUAR_CPU" "$GUAR_CPU" 12Gi 12Gi; wait_rollout; noise off
       measure D-static-guaranteed-quiet "$CONC" "$REQS" "$OUT" "$META" "static,guaranteed${GUAR_CPU},auto,quiet" ;;
    *) echo "unknown case $1"; exit 1 ;;
  esac
}

log "cases: $CASES  (concurrency $CONC, $REQS requests each, load generator on $BENCH_NODE)"
for c in $CASES; do run_case "$c"; done

log "restoring: policy none, vLLM as in k8s/kserve/vllm-isvc.yaml"
noise off
policy none
kubectl apply -f k8s/kserve/vllm-isvc.yaml >/dev/null
wait_rollout
echo
column -s, -t < "$OUT" | tail -n "$(( $(wc -w <<<"$CASES") + 1 ))"
echo
column -s'|' -t < "$META"
