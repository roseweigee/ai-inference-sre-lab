# Runbook: worker node down / vLLM unavailable

**Alerts:** `NodeNotReady` (critical), `VLLMDown` (critical), `PodPendingTooLong` (warning)

Typical cause in this lab: the Spot VM was preempted or stopped. In production: kernel panic, network loss,
kubelet crash, or a host maintenance event.

## 1. Confirm (≤ 2 min)
```bash
kubectl get nodes                                   # which node is NotReady, since when
kubectl -n llm get pods -o wide                     # where is vLLM, is it Terminating / Pending
gcloud compute instances list                       # is the VM RUNNING, TERMINATED, or gone (Spot delete)
```

## 2. Understand what Kubernetes is doing
- A NotReady node gets the taint `node.kubernetes.io/unreachable:NoExecute`.
- Pods tolerate it for **300 s by default**, then are evicted and recreated elsewhere.
- So expect ~5 min of downtime before rescheduling even starts, plus vLLM's own start time
  (image pull + model load + warm-up, ~2–4 min).

## 3. Check whether the pod can move
```bash
kubectl -n llm describe pod <new-pod> | sed -n '/Events/,$p'
```
- `0/2 nodes are available: 1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane}`
  → the only other node is the control plane, which is tainted on purpose. There is **no spare capacity**.
- `Insufficient cpu` / `Insufficient memory` → another node exists but cannot fit requests (4 CPU / 8 Gi).

## 4. Mitigate
- **Bring the node back** (fastest here): `gcloud compute instances start k3s-agent-1 --zone <zone>`
  → node Ready → the pending pod schedules.
- If the VM was deleted (Spot with `DELETE` action): `./infra/gcp-create.sh` for the agent only,
  update the inventory, `make cluster` to rejoin.
- **Do not** remove the control-plane taint to "get it running": inference load on the API server
  node degrades the whole cluster (see issue 10 in the technical doc).

## 5. Verify
- `kubectl get nodes` all Ready; vLLM pod `1/1 Running`; `curl` with the key returns 200.
- `NodeNotReady` and `VLLMDown` resolve in Alertmanager.

## 6. Follow up
- Record detect / mitigate / recover times in a postmortem (`chaos/postmortems/TEMPLATE.md`).
- Capacity question to answer: what is N+1 for this service? With one worker, any node loss = outage.
  Options: a second worker plus `replicas: 2` and a PodDisruptionBudget; or a mixed Spot + on-demand pool.
- Consider lowering `tolerationSeconds` for `node.kubernetes.io/unreachable` on vLLM to fail over faster.
