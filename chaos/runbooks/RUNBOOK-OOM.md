# Runbook: Pod OOMKilled / CrashLoopBackOff

**Alert:** `PodOOMKilled` (critical)

## 1. Confirm (≤ 2 min)
```bash
kubectl -n <ns> get pods                                  # RESTARTS climbing, CrashLoopBackOff
kubectl -n <ns> describe pod <pod> | grep -A5 'Last State' # Reason: OOMKilled, Exit Code: 137
```

## 2. Scope (≤ 3 min)
- One pod or every replica? One node or all nodes?
  `kubectl get pods -A -o wide | grep -v Running`
- Did anything change recently (deploy, config, traffic)? Check the Grafana dashboard and Loki logs:
  `{namespace="<ns>", pod=~"<pod>.*"}`
- Is the node under memory pressure? `kubectl describe node <node> | grep -A5 Conditions`

## 3. Compare with a healthy workload
- Diff resource settings against a pod that is running normally:
  `kubectl -n <ns> get pod <pod> -o jsonpath='{.spec.containers[*].resources}'`
- Look at actual usage before the kill: Grafana → `container_memory_working_set_bytes`

## 4. Mitigate
- Limit too low for real usage → raise the memory limit (and request) to measured peak + headroom.
- Limit missing entirely and the pod starves the node → add requests/limits.
- Genuine leak → roll back to the previous version, raise a ticket for the owning team.

## 5. Verify
- Pod Running, restarts stop increasing for 10 min, alert resolves.

## 6. Follow up
- Write a postmortem (`chaos/postmortems/TEMPLATE.md`).
- Check other workloads for the same gap:
  ```bash
  kubectl get pods -A -o json | jq -r '.items[] | select(any(.spec.containers[]; .resources.limits.memory == null)) | "\(.metadata.namespace)/\(.metadata.name)"'
  ```
- Consider a `LimitRange` per namespace so new workloads get defaults.
