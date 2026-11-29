#!/usr/bin/env bash
# Compare vLLM CPU tuning settings. For each experiment: patch env → wait Ready → load test.
# Results accumulate in bench/results/experiments.csv (one label per experiment).
#
# Before running:  numactl --hardware  (on the node) — adjust core ranges to the real NUMA layout.
set -euo pipefail
NS=llm
ISVC=vllm-cpu
OUT=bench/results/experiments.csv

# label | VLLM_CPU_OMP_THREADS_BIND | cpu limit
EXPERIMENTS=(
  "bind-auto|auto|6"
  "pin-0-3|0-3|6"
  "pin-0-5|0-5|6"
  "pin-0-3-limit4|0-3|4"
)

for exp in "${EXPERIMENTS[@]}"; do
  IFS='|' read -r label bind cpu <<<"$exp"
  echo "=== $label (bind=$bind cpu=$cpu) ==="

  kubectl -n "$NS" patch isvc "$ISVC" --type=json -p "[
    {\"op\":\"replace\",\"path\":\"/spec/predictor/containers/0/env/3/value\",\"value\":\"$bind\"},
    {\"op\":\"replace\",\"path\":\"/spec/predictor/containers/0/resources/limits/cpu\",\"value\":\"$cpu\"}
  ]"
  sleep 15
  kubectl -n "$NS" wait isvc/"$ISVC" --for=condition=Ready --timeout=900s

  # re-open port-forward to the new pod
  pkill -f "port-forward.*$ISVC" || true
  kubectl -n "$NS" port-forward svc/"$ISVC"-predictor 8080:80 >/dev/null 2>&1 &
  sleep 5

  python3 bench/loadtest.py --label "$label" --concurrency 1,4,8 --requests 32 --out "$OUT"
done

pkill -f "port-forward.*$ISVC" || true
echo "Done → $OUT"
