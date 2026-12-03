# shellcheck shell=bash
# Shared helpers for the CPU experiments (source it: `source bench/lib.sh`).
#
# Why these exist (all found on the first AWS run, 2026-12-03, see docs/labs/AWS-PLATFORM.zh-TW.md and docs/labs/AMD-EPYC-CPU-TUNING.zh-TW.md):
#  - run_load runs the load generator as a Job INSIDE the cluster, on k3s-server. The laptop's
#    `kubectl port-forward` goes laptop → API server → kubelet → pod; over a mobile network it timed out
#    under 8 concurrent requests, and it can stay attached to a pod that no longer exists.
#  - wait_rollout breaks the rolling-update deadlock: with one agent and a 4-CPU request, the new pod
#    cannot fit while the old one is still running, so the rollout waits forever.
#  - every measured run is preceded by a warm-up run: the first run after a restart was 8% slower.
#  - throttle_* read the cgroup counters directly: the Grafana panel averages over minutes and hides
#    a 30-second test.

NS=${NS:-llm}
ISVC=${ISVC:-vllm-cpu}
DEPLOY=${DEPLOY:-${ISVC}-predictor}
SEL="serving.kserve.io/inferenceservice=${ISVC}"
BENCH_NODE=${BENCH_NODE:-k3s-server}      # load generator runs here, never on the node under test
MODEL=${MODEL:-Qwen/Qwen2.5-0.5B-Instruct}

log() { echo "$(date '+%H:%M:%S') $*"; }

# ---------- InferenceService changes ----------

# env index 3 = VLLM_CPU_OMP_THREADS_BIND in k8s/kserve/vllm-isvc.yaml
# A drain also evicts the KServe controller and cert-manager if they ran on the agent. Until they are
# Ready again their admission webhooks have no endpoints and every `kubectl patch isvc` is rejected.
wait_platform() {
  local ns
  for ns in cert-manager kserve; do
    kubectl get ns "$ns" >/dev/null 2>&1 || continue
    log "waiting for deployments in $ns"
    kubectl -n "$ns" wait --for=condition=Available deploy --all --timeout=600s >/dev/null
  done
  # Available can flip before the webhook Service has an endpoint; give it up to 2 more minutes.
  local _
  for _ in $(seq 24); do
    [ -n "$(kubectl -n kserve get endpoints kserve-webhook-server-service \
            -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null)" ] && return 0
    sleep 5
  done
  log "kserve webhook still has no endpoints"; return 1
}

set_bind_and_resources() {  # bind cpu_request cpu_limit mem_request mem_limit
  kubectl -n "$NS" patch isvc "$ISVC" --type=json -p "[
    {\"op\":\"replace\",\"path\":\"/spec/predictor/containers/0/env/3/value\",\"value\":\"$1\"},
    {\"op\":\"replace\",\"path\":\"/spec/predictor/containers/0/resources\",\"value\":
      {\"requests\":{\"cpu\":\"$2\",\"memory\":\"$4\"},\"limits\":{\"cpu\":\"$3\",\"memory\":\"$5\"}}}]" >/dev/null
}

# The ReplicaSet the Deployment is rolling TO. Not "the newest ReplicaSet": rolling back to an earlier
# pod template (the restore step) reuses that template's OLD ReplicaSet, so creation time points at the
# wrong one. The Deployment's revision annotation always matches its current ReplicaSet.
newest_hash() {
  local rev
  rev=$(kubectl -n "$NS" get deploy "$DEPLOY" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}')
  kubectl -n "$NS" get rs -l "$SEL" -o json | python3 -c '
import json, sys
rev = sys.argv[1]
for rs in json.load(sys.stdin)["items"]:
    if rs["metadata"].get("annotations", {}).get("deployment.kubernetes.io/revision") == rev:
        print(rs["metadata"]["labels"]["pod-template-hash"]); break
' "$rev"
}
wait_rollout() {
  local deadline=$((SECONDS + ${ROLLOUT_TIMEOUT:-1200})) pending_checks=0 hash
  sleep 5
  while ((SECONDS < deadline)); do
    hash=$(newest_hash)
    if kubectl -n "$NS" get pods -l "$SEL,pod-template-hash=$hash" \
         -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True \
       && [ -z "$(kubectl -n "$NS" get pods -l "$SEL,pod-template-hash!=$hash" -o name 2>/dev/null)" ]; then
      kubectl -n "$NS" wait isvc/"$ISVC" --for=condition=Ready --timeout=300s >/dev/null
      log "rollout done: $(kubectl -n "$NS" get pods -l "$SEL" -o jsonpath='{.items[0].metadata.name}')"
      return 0
    fi
    if kubectl -n "$NS" get pods -l "$SEL,pod-template-hash=$hash" \
         -o jsonpath='{.items[*].status.phase}' | grep -q Pending; then
      pending_checks=$((pending_checks + 1))
      if ((pending_checks >= 3)); then
        log "new pod Pending (not enough CPU for old + new): deleting the old pods"
        kubectl -n "$NS" get pods -l "$SEL,pod-template-hash=$hash" -o wide | tail -n +2
        kubectl -n "$NS" delete pods -l "$SEL,pod-template-hash!=$hash" --wait=false >/dev/null 2>&1 || true
        pending_checks=0
      fi
    else
      pending_checks=0
    fi
    sleep 10
  done
  log "rollout did not finish; last events:"
  kubectl -n "$NS" describe pods -l "$SEL" | tail -20
  return 1
}

# ---------- what the pod actually got ----------

pod_name() { kubectl -n "$NS" get pods -l "$SEL" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}'; }

cpuset_info() {  # prints: qos | cpus_allowed | omp core ids
  local pod qos allowed cores
  pod=$(pod_name)
  qos=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.qosClass}')
  allowed=$(kubectl -n "$NS" exec "$pod" -- grep Cpus_allowed_list /proc/1/status | awk '{print $2}')
  cores=$(kubectl -n "$NS" logs "$pod" | grep -m1 -o "core ids=\[[0-9, ]*\]" | sed 's/core ids=//; s/ //g')
  echo "${qos}|${allowed}|${cores:-unknown}"
}

throttle_snapshot() {  # prints: nr_periods nr_throttled
  kubectl -n "$NS" exec "$(pod_name)" -- cat /sys/fs/cgroup/cpu.stat \
    | awk '/^nr_periods/{p=$2} /^nr_throttled/{t=$2} END{print p, t}'
}

throttle_ratio() {  # "p1 t1" "p2 t2" → share of CFS periods throttled between the two snapshots
  python3 - "$1" "$2" <<'PY'
import sys
p1, t1 = map(int, sys.argv[1].split()); p2, t2 = map(int, sys.argv[2].split())
print(f"{(t2 - t1) / (p2 - p1):.3f}" if p2 > p1 else "nan")
PY
}

# ---------- load generator as an in-cluster Job ----------

run_load() {  # label concurrency requests out_csv|-   ("-" = warm-up, results not kept)
  local label=$1 conc=$2 reqs=$3 out=$4 job
  job="bench-$(date +%s)"
  kubectl -n "$NS" create configmap bench-loadtest --from-file=bench/loadtest.py \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${job}
  labels: { app: bench-loadtest }
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      nodeSelector: { kubernetes.io/hostname: ${BENCH_NODE} }
      tolerations:
        - { key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule }
      containers:
        - name: loadtest
          image: python:3.12-slim
          command: ["sh", "-c"]
          args:
            - >-
              pip install -q --disable-pip-version-check httpx==0.28.1 &&
              python /bench/loadtest.py --base-url http://${DEPLOY}.${NS}.svc --model ${MODEL}
              --label ${label} --concurrency ${conc} --requests ${reqs} --out /tmp/out.csv &&
              echo CSV_BEGIN && cat /tmp/out.csv && echo CSV_END
          env:
            - name: VLLM_API_KEY
              valueFrom: { secretKeyRef: { name: vllm-api-key, key: api-key } }
          resources:
            requests: { cpu: 200m, memory: 128Mi }
            limits: { memory: 512Mi }
          volumeMounts: [{ name: bench, mountPath: /bench }]
      volumes:
        - { name: bench, configMap: { name: bench-loadtest } }
EOF
  if ! kubectl -n "$NS" wait job/"$job" --for=condition=complete --timeout="${LOAD_TIMEOUT:-1800}s" >/dev/null; then
    log "load job $job failed:"; kubectl -n "$NS" logs job/"$job" | tail -20; return 1
  fi
  kubectl -n "$NS" logs job/"$job" | grep "^{'label'" || true
  if [ "$out" != "-" ]; then
    local from=1                       # keep the CSV header only when the file is new
    mkdir -p "$(dirname "$out")"
    [ -s "$out" ] && from=2
    kubectl -n "$NS" logs job/"$job" | sed -n '/^CSV_BEGIN$/,/^CSV_END$/p' | sed '1d;$d' \
      | tail -n +"$from" >> "$out"
  fi
}

# warm-up (discarded) → snapshot → measured run → snapshot; appends one meta row
measure() {  # label concurrency requests out_csv meta_csv extra_meta
  local label=$1 conc=$2 reqs=$3 out=$4 meta=$5 extra=$6 before after info ratio
  log "warm-up for $label"
  run_load "warmup-$label" "$conc" 16 - >/dev/null
  info=$(cpuset_info)
  before=$(throttle_snapshot)
  log "measuring $label (concurrency $conc, $reqs requests)"
  run_load "$label" "$conc" "$reqs" "$out"
  after=$(throttle_snapshot)
  ratio=$(throttle_ratio "$before" "$after")
  [ -s "$meta" ] || echo "label|setup|qos|cpus_allowed|omp_cores|throttled_share" > "$meta"
  echo "${label}|${extra}|${info}|${ratio}" | tee -a "$meta"
}
