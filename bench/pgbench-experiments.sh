#!/usr/bin/env bash
# PostgreSQL on AMD EPYC: does the CPU Manager lesson from vLLM carry over to a database?
#
# Same node (m7a.2xlarge, EPYC 9R14), same kubelet CPU Manager static policy, same measurements
# (throughput, latency, cgroup throttling, perf) as docs/labs/AMD-EPYC-CPU-TUNING.zh-TW.md, different workload:
# pgbench's read-only test (-S), one indexed primary-key lookup per transaction, the data set in memory,
# so the database is CPU-bound and the CPU settings are what decides the result.
#
#   burstable    requests 2 / limit 4 CPU: shared pool (any of the free cores), CFS quota 4 CPUs
#   guaranteed   requests 4 = limit 4 CPU: CPU Manager static gives it 4 exclusive cores, same quota
#
# Both get the same amount of CPU time (quota 4). What differs is WHERE it may run: spread over the shared
# pool, or on 4 cores of its own. PostgreSQL is one process per connection, so with more clients than cores
# the two set-ups behave differently, which is what the client sweep (1 → 32) shows.
#
# The vLLM InferenceService is deleted first: it holds 6 exclusive cores and the node has 8.
# pgbench runs as a Job on k3s-server, never on the node under test.
#
# Usage:  ./bench/pgbench-experiments.sh                       # both configs, clients 1 2 4 8 16 32, 45 s each
#         CLIENTS="4 16" SECONDS_PER_RUN=30 ./bench/pgbench-experiments.sh
#         PROFILE=0 ./bench/pgbench-experiments.sh             # skip the perf profile at the end
# Results: bench/results/pgbench.csv ; perf output in bench/perf/out/k3s-agent-1/
set -euo pipefail
cd "$(dirname "$0")/.."
source bench/lib.sh

PGNS=pgbench
CONFIGS=${CONFIGS:-burstable guaranteed}
CLIENTS=${CLIENTS:-1 2 4 8 16 32}
SECONDS_PER_RUN=${SECONDS_PER_RUN:-45}
SCALE=${SCALE:-100}                 # 100 → 10 million rows in pgbench_accounts, about 1.5 GB
PROFILE=${PROFILE:-1}
OUT=bench/results/pgbench.csv
export ANSIBLE_CONFIG=ansible/ansible.cfg

pg_pod() { kubectl -n "$PGNS" get pods -l app=postgres --field-selector=status.phase=Running \
             -o jsonpath='{.items[0].metadata.name}'; }

cpu_stat() {  # prints: nr_periods nr_throttled usage_usec
  kubectl -n "$PGNS" exec "$(pg_pod)" -- cat /sys/fs/cgroup/cpu.stat \
    | awk '/^nr_periods/{p=$2} /^nr_throttled/{t=$2} /^usage_usec/{u=$2} END{print p, t, u}'
}

pgbench_job() {  # name timeout_s "pgbench args..."  → prints the job log
  # The database name goes last. pgbench does not take it from -U: without it the name falls back to
  # PGDATABASE, then PGUSER, then the login name, which is "root" in the postgres image (20:13 run).
  local name=$1 timeout=$2 args=$3
  kubectl -n "$PGNS" delete job "$name" --ignore-not-found >/dev/null
  kubectl -n "$PGNS" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata: { name: ${name} }
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 3600     # keep finished jobs (and their logs) for an hour
  template:
    spec:
      restartPolicy: Never
      nodeSelector: { kubernetes.io/hostname: ${BENCH_NODE} }
      tolerations:
        - { key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule }
      containers:
        - name: pgbench
          image: postgres:17-bookworm
          command: ["sh", "-c", "pgbench -h postgres.${PGNS}.svc -U postgres ${args} postgres"]
          env:
            - name: PGPASSWORD
              valueFrom: { secretKeyRef: { name: postgres, key: password } }
          resources:
            requests: { cpu: 500m, memory: 256Mi }
            limits: { memory: 1Gi }
EOF
  # Poll for success OR failure. `kubectl wait --for=condition=complete` alone sits out the whole timeout
  # when the job fails (first run, 17:49: a failed init was only noticed 15 minutes later).
  local deadline=$((SECONDS + timeout)) ok fail
  while ((SECONDS < deadline)); do
    ok=$(kubectl -n "$PGNS" get job "$name" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)
    fail=$(kubectl -n "$PGNS" get job "$name" -o jsonpath='{.status.failed}' 2>/dev/null || true)
    [ "${ok:-0}" -ge 1 ] && { kubectl -n "$PGNS" logs job/"$name"; return 0; }
    [ "${fail:-0}" -ge 1 ] && break
    sleep 5
  done
  log "pgbench job $name did not succeed. Its log:"
  kubectl -n "$PGNS" logs job/"$name" 2>&1 | tail -20
  log "job pods:"; kubectl -n "$PGNS" get pods -l job-name="$name" -o wide 2>&1
  log "postgres pod:"; kubectl -n "$PGNS" get pods -l app=postgres -o wide 2>&1
  kubectl -n "$PGNS" logs deploy/postgres --tail=15 2>&1
  return 1
}

deploy() {  # cpu_request cpu_limit
  kubectl -n "$PGNS" patch deploy postgres --type=json -p "[
    {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/resources\",\"value\":
      {\"requests\":{\"cpu\":\"$1\",\"memory\":\"8Gi\"},\"limits\":{\"cpu\":\"$2\",\"memory\":\"8Gi\"}}}]" >/dev/null
  kubectl -n "$PGNS" rollout status deploy/postgres --timeout=300s >/dev/null
  kubectl -n "$PGNS" wait pod -l app=postgres --for=condition=Ready --timeout=300s >/dev/null
  local pod; pod=$(pg_pod)
  log "postgres pod $pod: QoS $(kubectl -n "$PGNS" get pod "$pod" -o jsonpath='{.status.qosClass}'), cpus $(
    kubectl -n "$PGNS" exec "$pod" -- grep Cpus_allowed_list /proc/1/status | awk '{print $2}')"
  log "loading pgbench data (scale $SCALE, about a minute)"
  pgbench_job pg-init 900 "-i -s ${SCALE} --quiet" | tail -2
}

# ---------- 1. make room and deploy ----------
if kubectl -n "$NS" get isvc "$ISVC" >/dev/null 2>&1; then
  log "deleting the vLLM InferenceService to free its 6 exclusive cores (restore: kubectl apply -f k8s/kserve/vllm-isvc.yaml)"
  kubectl -n "$NS" delete isvc "$ISVC" --wait=true >/dev/null
  kubectl -n "$NS" wait pod -l "$SEL" --for=delete --timeout=300s >/dev/null 2>&1 || true
fi
kubectl apply -f k8s/pgbench/postgres.yaml >/dev/null
if ! kubectl -n "$PGNS" get secret postgres >/dev/null 2>&1; then
  # random password created in the cluster only; it never touches the repo or the terminal history
  kubectl -n "$PGNS" create secret generic postgres --from-literal=password="$(openssl rand -hex 16)" >/dev/null
fi
log "CPU Manager policy on the agent: $(ansible -i "${INVENTORY:-ansible/inventory/hosts.ini}" agents -b -m command \
  -a "cat /var/lib/kubelet/cpu_manager_state" 2>/dev/null | grep -o '"policyName":"[a-z]*"' | cut -d'"' -f4 | head -1)"

[ -s "$OUT" ] || echo "config,clients,tps,latency_avg_ms,throttled_share,cpu_cores_used,qos,cpus_allowed" > "$OUT"

# ---------- 2. client sweep per configuration ----------
for cfg in $CONFIGS; do
  case $cfg in
    burstable)  deploy 2 4 ;;
    guaranteed) deploy 4 4 ;;
    *) log "unknown config $cfg"; exit 1 ;;
  esac
  pod=$(pg_pod)
  qos=$(kubectl -n "$PGNS" get pod "$pod" -o jsonpath='{.status.qosClass}')
  cpus=$(kubectl -n "$PGNS" exec "$pod" -- grep Cpus_allowed_list /proc/1/status | awk '{print $2}')
  log "warm-up (15 s, 8 clients)"
  pgbench_job pg-warmup 300 "-S -M prepared -n -c 8 -j 4 -T 15" >/dev/null
  for c in $CLIENTS; do
    j=$(( c < 4 ? c : 4 ))
    read -r p1 t1 u1 <<<"$(cpu_stat)"
    log "$cfg: $c clients, ${SECONDS_PER_RUN} s"
    res=$(pgbench_job "pg-$cfg-$c" $((SECONDS_PER_RUN + 300)) "-S -M prepared -n -c $c -j $j -T $SECONDS_PER_RUN")
    read -r p2 t2 u2 <<<"$(cpu_stat)"
    # awk, not grep -P: macOS grep has no -P
    tps=$(awk '/^tps = /{v=$3} END{print v}' <<<"$res")
    lat=$(awk '/^latency average = /{print $4}' <<<"$res")
    thr=$(python3 -c "print(f'{($t2-$t1)/($p2-$p1):.3f}' if $p2>$p1 else 'nan')")
    used=$(python3 -c "print(f'{($u2-$u1)/1e6/$SECONDS_PER_RUN:.2f}')")
    echo "$cfg,$c,$tps,$lat,$thr,$used,$qos,$cpus" | tee -a "$OUT"
  done
done

# ---------- 3. perf profile of the last configuration under 16 clients ----------
if [ "$PROFILE" = 1 ]; then
  log "profiling: 16 clients for 150 s, perf starts after 30 s"
  pgbench_job pg-profile 600 "-S -M prepared -n -c 16 -j 4 -T 150" > /tmp/pg-profile.log &
  LOAD=$!
  sleep 30
  ansible-playbook -i "${INVENTORY:-ansible/inventory/hosts.ini}" ansible/playbooks/profile.yml \
    -e duration=30 -e record_seconds=30
  wait $LOAD
  grep -E "tps =|latency average" /tmp/pg-profile.log || true
fi

echo
column -t -s, "$OUT"
log "done. Results: $OUT. Next: make aws-destroy (answer yes)."
