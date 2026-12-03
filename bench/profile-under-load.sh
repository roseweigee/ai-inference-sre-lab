#!/usr/bin/env bash
# Profile the inference node while it is busy: start a load Job in the cluster, wait for it to reach steady
# state, then run ansible/playbooks/profile.yml (counter check, perf stat, perf record + flame graph, uProf if
# installed). Results land in bench/perf/out/<node>/.
#
#   ./bench/profile-under-load.sh            # profiles whatever vLLM configuration is running now
#   REQS=480 RAMP=60 DURATION=60 ./bench/profile-under-load.sh
#
# Why steady state: the first minute after a load starts includes warm-up (compilation, empty caches),
# which would show up as hot functions that do not matter in normal operation.
set -euo pipefail
cd "$(dirname "$0")/.."
source bench/lib.sh

REQS=${REQS:-600}          # 6-7 minutes at c=8: longer than ramp + perf stat + perf record + uProf
RAMP=${RAMP:-60}
DURATION=${DURATION:-60}
RECORD=${RECORD:-30}
export ANSIBLE_CONFIG=ansible/ansible.cfg

log "vLLM now: $(cpuset_info)   (qos|cpus_allowed|omp cores)"
log "warm-up"
run_load warmup-profile 8 16 - >/dev/null
log "starting load in the background: concurrency 8, $REQS requests"
run_load profile-load 8 "$REQS" bench/results/profile-load.csv > /tmp/profile-load.log 2>&1 &
LOAD=$!
trap 'kill $LOAD 2>/dev/null || true' EXIT

log "waiting ${RAMP}s for steady state"
sleep "$RAMP"
ansible-playbook -i "${INVENTORY:-ansible/inventory/hosts.ini}" ansible/playbooks/profile.yml \
  -e duration="$DURATION" -e record_seconds="$RECORD"

log "waiting for the load Job to finish"
wait $LOAD && trap - EXIT
cat /tmp/profile-load.log
ls -1 bench/perf/out/*/
