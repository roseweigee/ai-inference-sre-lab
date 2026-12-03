#!/usr/bin/env bash
# AMD EPYC CCX experiment: same number of OpenMP threads, placed inside ONE CCX (shared L3) or split
# across TWO CCXs. Tells whether vLLM on CPU is sensitive to L3 locality.
#
# Needs an instance whose agent CPUs span at least two L3 groups. On m7a.2xlarge (8 vCPU) the CPUs
# usually share one L3, so the script reports that and stops; m7a.4xlarge (16 vCPU) or larger is the
# instance to use (set agent_instance_type in infra/aws/envs/dev/terraform.tfvars; needs Spot quota).
#
# Results: bench/results/ccx.csv and bench/results/ccx-meta.csv
set -euo pipefail
cd "$(dirname "$0")/.."
source bench/lib.sh
export ANSIBLE_CONFIG=ansible/ansible.cfg
INV=${INVENTORY:-ansible/inventory/hosts.ini}
AGENT=${AGENT:-k3s-agent-1}
THREADS=${THREADS:-4}             # even number; split half/half in the cross-CCX case
CONC=${CONC:-8}
REQS=${REQS:-80}
OUT=bench/results/ccx.csv
META=bench/results/ccx-meta.csv

groups=$(ansible -i "$INV" "$AGENT" -b -m shell \
  -a 'cat /sys/devices/system/cpu/cpu*/cache/index3/shared_cpu_list | sort -u' | tail -n +2)
log "L3 groups on $AGENT: $(echo "$groups" | tr '\n' ' ')"

# expand "0-3,8-11" → cores; pick CPUs that are not CPU 0 (left to the OS)
read -r same cross < <(python3 - "$THREADS" <<PY
import sys
n = int(sys.argv[1])
def expand(s):
    out = []
    for part in s.split(","):
        a, _, b = part.partition("-")
        out += list(range(int(a), int(b or a) + 1))
    return [c for c in out if c != 0]
groups = [expand(g) for g in """$groups""".split()]
if len(groups) < 2 or min(len(g) for g in groups[:2]) < n // 2 or len(groups[0]) < n:
    print("single single")
else:
    same = groups[0][:n]
    cross = groups[0][: n // 2] + groups[1][: n // 2]
    print(",".join(map(str, same)), ",".join(map(str, cross)))
PY
)

if [ "$same" = single ]; then
  log "all agent CPUs share one L3 (one CCX), or the groups are too small for $THREADS threads."
  log "Nothing to compare on this instance type; use a larger one (e.g. m7a.4xlarge). Topology:"
  ./bench/cpu-topology.sh
  echo "single-ccx|$(echo "$groups" | tr '\n' ' ')|n/a|n/a|n/a|n/a" >> "$META"
  exit 0
fi

limit=$((THREADS + 1))            # one spare core for the API server process, so the quota is not the bottleneck
for variant in "same-ccx|$same" "cross-ccx|$cross"; do
  IFS='|' read -r name cpus <<<"$variant"
  log "=== $name: OMP threads on CPUs $cpus (limit $limit) ==="
  set_bind_and_resources "$cpus" "$THREADS" "$limit" 8Gi 12Gi
  wait_rollout
  measure "$name-${THREADS}t" "$CONC" "$REQS" "$OUT" "$META" "bind=$cpus,limit=$limit"
done

kubectl apply -f k8s/kserve/vllm-isvc.yaml >/dev/null && wait_rollout
column -s'|' -t < "$META"
