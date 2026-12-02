#!/usr/bin/env bash
# CPU Manager experiment: does giving vLLM EXCLUSIVE cores protect it from a noisy neighbour?
#
#   A  policy=none,   vLLM Burstable (requests 4 / limits 6), no neighbour       → baseline
#   B  policy=none,   vLLM Burstable,                          noisy neighbour   → how much does sharing hurt?
#   C  policy=static, vLLM Guaranteed (6 CPUs = requests = limits), noisy neighbour → does isolation help?
#
# bench/experiments.sh compares OpenMP thread binding INSIDE the container; this one compares how
# Kubernetes assigns cores TO the container. Results → bench/results/cpumanager.csv (label = A/B/C).
# Needs: VLLM_API_KEY exported, the venv active, inventory set (switching policy drains the node).
set -euo pipefail
NS=llm
ISVC=vllm-cpu
DEPLOY=${ISVC}-predictor
PORT=18080
OUT=bench/results/cpumanager.csv
CONC=${CONC:-1,4,8}
REQS=${REQS:-32}
ANSIBLE="ansible-playbook -i ansible/inventory/hosts.ini"
export ANSIBLE_CONFIG=ansible/ansible.cfg

resources() {  # requests_cpu limits_cpu requests_mem limits_mem
  kubectl -n "$NS" patch isvc "$ISVC" --type=json -p "[
    {\"op\":\"replace\",\"path\":\"/spec/predictor/containers/0/resources\",\"value\":
      {\"requests\":{\"cpu\":\"$1\",\"memory\":\"$3\"},\"limits\":{\"cpu\":\"$2\",\"memory\":\"$4\"}}}]"
  sleep 10
  kubectl -n "$NS" rollout status deploy/"$DEPLOY" --timeout=900s
  kubectl -n "$NS" wait isvc/"$ISVC" --for=condition=Ready --timeout=900s
}

show_cpuset() {  # which cores the vLLM container may run on, and its QoS class
  pod=$(kubectl -n "$NS" get pod -l serving.kserve.io/inferenceservice=$ISVC -o jsonpath='{.items[0].metadata.name}')
  echo "QoS: $(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.qosClass}')"
  echo "Cpus_allowed_list: $(kubectl -n "$NS" exec "$pod" -- grep Cpus_allowed_list /proc/1/status | awk '{print $2}')"
}

run() {  # label
  pkill -f "port-forward.*${PORT}" || true
  kubectl -n "$NS" port-forward svc/"$DEPLOY" ${PORT}:80 >/dev/null 2>&1 &
  sleep 5
  curl -s -o /dev/null "http://127.0.0.1:${PORT}/v1/completions" \
    -H "Authorization: Bearer ${VLLM_API_KEY}" -H "Content-Type: application/json" \
    -d '{"model":"Qwen/Qwen2.5-0.5B-Instruct","prompt":"hi","max_tokens":8}'
  python3 bench/loadtest.py --base-url "http://127.0.0.1:${PORT}" --label "$1" \
    --concurrency "$CONC" --requests "$REQS" --out "$OUT"
}

noise() {  # on|off
  if [ "$1" = on ]; then
    kubectl apply -f bench/noisy-neighbor.yaml
    kubectl -n "$NS" rollout status deploy/noisy-neighbor --timeout=300s
    sleep 20   # let stress-ng install and spin up
  else
    kubectl -n "$NS" delete -f bench/noisy-neighbor.yaml --ignore-not-found
  fi
}

echo "=== A: policy none, Burstable, quiet ==="
$ANSIBLE ansible/playbooks/cpu-manager.yml -e cpu_manager_policy=none
resources 4 6 8Gi 12Gi; show_cpuset; noise off; run A-none-quiet

echo "=== B: policy none, Burstable, noisy neighbour ==="
noise on; run B-none-noisy; noise off

echo "=== C: policy static, Guaranteed 6 CPUs, noisy neighbour ==="
$ANSIBLE ansible/playbooks/cpu-manager.yml -e cpu_manager_policy=static
resources 6 6 12Gi 12Gi; show_cpuset; noise on; run C-static-noisy; noise off

# leave the cluster as it was
$ANSIBLE ansible/playbooks/cpu-manager.yml -e cpu_manager_policy=none
resources 4 6 8Gi 12Gi
pkill -f "port-forward.*${PORT}" || true
echo "Done → $OUT  (compare tokens_per_s and p95_s of A, B, C)"
