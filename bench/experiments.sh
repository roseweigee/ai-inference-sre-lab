#!/usr/bin/env bash
# CPU pinning experiment: does vLLM on EPYC run faster on physical cores only, or with SMT siblings too?
# For each setting: patch the InferenceService → wait for the new pod → load test.
# Results accumulate in bench/results/experiments.csv (one label per setting).
#
# Node layout (lscpu): 1 socket, 4 physical cores × 2 threads = CPUs 0-7.
# Check which CPU numbers are SMT siblings before reading the results:
#   lscpu -e=CPU,CORE     (on the node)
#
# Needs: VLLM_API_KEY exported, the venv active.
set -euo pipefail
NS=llm
ISVC=vllm-cpu
DEPLOY=${ISVC}-predictor
PORT=18080                       # not 8080: see issue 9 in docs (port collision)
OUT=bench/results/experiments.csv
CONC=${CONC:-1,4,8,16}
REQS=${REQS:-32}

# label | VLLM_CPU_OMP_THREADS_BIND | cpu limit
EXPERIMENTS=(
  "bind-auto|auto|6"             # baseline: vLLM picks (physical cores only)
  "pin-0-3|0-3|6"                # 4 CPUs explicitly
  "pin-0-7|0-7|8"                # all 8 hardware threads, limit raised so the quota is not the bottleneck
)

forward() {
  pkill -f "port-forward.*${PORT}" || true
  kubectl -n "$NS" port-forward svc/"$DEPLOY" ${PORT}:80 >/dev/null 2>&1 &
  sleep 5
}

for exp in "${EXPERIMENTS[@]}"; do
  IFS='|' read -r label bind cpu <<<"$exp"
  echo "=== $label (bind=$bind cpu limit=$cpu) ==="

  # env index 3 = VLLM_CPU_OMP_THREADS_BIND in k8s/kserve/vllm-isvc.yaml
  kubectl -n "$NS" patch isvc "$ISVC" --type=json -p "[
    {\"op\":\"replace\",\"path\":\"/spec/predictor/containers/0/env/3/value\",\"value\":\"$bind\"},
    {\"op\":\"replace\",\"path\":\"/spec/predictor/containers/0/resources/limits/cpu\",\"value\":\"$cpu\"}
  ]"
  sleep 10
  kubectl -n "$NS" rollout status deploy/"$DEPLOY" --timeout=900s
  kubectl -n "$NS" wait isvc/"$ISVC" --for=condition=Ready --timeout=900s
  kubectl -n "$NS" get pods -o wide -l serving.kserve.io/inferenceservice=$ISVC

  forward
  # one warm-up request so compile/warm-up time is not counted
  curl -s -o /dev/null "http://127.0.0.1:${PORT}/v1/completions" \
    -H "Authorization: Bearer ${VLLM_API_KEY}" -H "Content-Type: application/json" \
    -d '{"model":"Qwen/Qwen2.5-0.5B-Instruct","prompt":"hi","max_tokens":8}'

  python3 bench/loadtest.py --base-url "http://127.0.0.1:${PORT}" --label "$label" \
    --concurrency "$CONC" --requests "$REQS" --out "$OUT"
done

# restore the baseline setting
kubectl -n "$NS" patch isvc "$ISVC" --type=json -p '[
  {"op":"replace","path":"/spec/predictor/containers/0/env/3/value","value":"auto"},
  {"op":"replace","path":"/spec/predictor/containers/0/resources/limits/cpu","value":"6"}
]'
pkill -f "port-forward.*${PORT}" || true
echo "Done → $OUT"
