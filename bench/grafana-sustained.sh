#!/usr/bin/env bash
# Sustained load for Grafana screenshots: one config at a time, ~8 minutes of continuous c=8 load,
# then a pause so the "Kubernetes / Compute Resources / Pod" dashboard can be captured.
#
# Why this exists: the experiment runs in experiments-cpumanager.sh last ~30-60 s each, and Grafana's
# rate(...[5m]) averages them with idle time, so the panels look far better than reality. A run that is
# longer than the rate window lets the panel reach the real plateau, comparable to the 10-minute
# "auto binding" run captured in the morning.
#
#   bind    policy none,   Burstable  req 4 / limit 6, OMP bound to 0-5   (the morning "fix")
#   static  policy static, Guaranteed 6 / 6,           OMP auto           (the CPU Manager fix)
#
# Usage:   ./bench/grafana-sustained.sh                  # both phases, bind first
#          PHASES=static ./bench/grafana-sustained.sh    # just one
# Results: bench/results/grafana-sustained.csv and grafana-sustained-meta.csv (cpu.stat over the same window)
set -euo pipefail
cd "$(dirname "$0")/.."
source bench/lib.sh

PHASES=${PHASES:-bind static}
CONC=${CONC:-8}
OUT=bench/results/grafana-sustained.csv
META=bench/results/grafana-sustained-meta.csv
ANSIBLE="ansible-playbook -i ${INVENTORY:-ansible/inventory/hosts.ini}"
export ANSIBLE_CONFIG=ansible/ansible.cfg

current_policy() {  # read it from the node instead of assuming: avoids a needless drain
  ansible -i "${INVENTORY:-ansible/inventory/hosts.ini}" agents -b -m command \
    -a "cat /var/lib/kubelet/cpu_manager_state" 2>/dev/null | grep -o '"policyName":"[a-z]*"' | cut -d'"' -f4 | head -1
}
policy() {  # none|static
  if [ "$(current_policy)" = "$1" ]; then log "CPU Manager policy already $1"; return; fi
  log "switching kubelet CPU Manager policy to $1 (drains the agent)"
  $ANSIBLE ansible/playbooks/cpu-manager.yml -e cpu_manager_policy="$1"
  wait_platform
}

sustain() {  # label requests setup
  local label=$1 reqs=$2 setup=$3 before after info start end pod
  log "warm-up for $label"
  run_load "warmup-$label" "$CONC" 16 - >/dev/null
  info=$(cpuset_info)
  pod=$(pod_name)
  before=$(throttle_snapshot)
  start=$(date -u +%H:%M)
  log "sustained load: $label, concurrency $CONC, $reqs requests (about 8 minutes). Do not close this window."
  run_load "$label" "$CONC" "$reqs" "$OUT"
  end=$(date -u +%H:%M)
  after=$(throttle_snapshot)
  [ -s "$META" ] || echo "label|setup|qos|cpus_allowed|omp_cores|throttled_share|pod|utc_start|utc_end" > "$META"
  echo "${label}|${setup}|${info}|$(throttle_ratio "$before" "$after")|${pod}|${start}|${end}" | tee -a "$META"
  cat <<EOF

========================================================================
  Screenshot now (Grafana → Dashboards → Kubernetes / Compute Resources / Pod)
    namespace : $NS
    pod       : $pod
    time      : Last 15 minutes   (load ran ${start}–${end} UTC)
  Grafana is at http://localhost:3000 if this is running in another window:
    kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80
========================================================================
EOF
  read -r -p "Press Enter after the screenshot to continue... " _
}

for p in $PHASES; do
  case $p in
    bind)
      policy none
      set_bind_and_resources 0-5 4 6 8Gi 12Gi; wait_rollout
      sustain sustained-none-burstable-bind0-5 640 "none,req4/lim6,bind0-5" ;;
    static)
      policy static
      set_bind_and_resources auto 6 6 12Gi 12Gi; wait_rollout
      sustain sustained-static-guaranteed6-auto 800 "static,guaranteed6,auto" ;;
    *) echo "unknown phase $p"; exit 1 ;;
  esac
done

echo
column -s'|' -t < "$META"
log "done. The cluster is left as it is; run 'make aws-destroy' when finished."
