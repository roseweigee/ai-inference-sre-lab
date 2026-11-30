# Postmortem: the only worker node fails, inference down for ~16 minutes (drill)

[繁體中文](2026-11-30-node-down-drill.zh-TW.md)

| | |
|---|---|
| Date | 2026-11-30 |
| Type | Failure drill (Spot VM reclaim simulated by stopping `k3s-agent-1`) |
| Outage | ~16 minutes (14:40:33 VM stopped → 14:56:28 vLLM back) |
| Time to detect | ~2 minutes (`NodeNotReady` firing by 14:42:53) |
| Severity | critical (lab, no real users) |
| Author | Rhosyn Wei |

## Summary

The only worker node, `k3s-agent-1`, was stopped. Monitoring had been moved to the control plane (acting as the infra node) before the drill, so alerts fired within about 2 minutes. Kubernetes evicted vLLM after about 5.5 minutes, but the new pod had nowhere to go: the only surviving node is the control plane, which does not accept workloads. The service stayed down until the node came back and the model reloaded.

The drill surfaced **6 problems**, 4 of them unexpected: platform components also living only on the worker, an alert storm, a long default eviction delay, and **the node coming back under a different name, leaving a stale Node object behind**.

## Timeline

| Time | Event |
|------|-------|
| 14:3x | **Pre-drill check**: Prometheus and Grafana were on the worker about to be stopped, so monitoring would have died with it. Pinned monitoring to the control plane (infra node) before starting |
| 14:39:36 | Drill starts: stopping `k3s-agent-1` |
| 14:40:33 | VM stopped |
| 14:42:44 | `VLLMDown` fires (condition held for 2 minutes) |
| by 14:42:53 | `NodeNotReady` fires; about 20 built-in alerts fire at the same time (alert storm) |
| ~14:46:00 | vLLM evicted (after the default 300 s); the new pod is stuck Pending |
| 14:47 | Root cause confirmed: `0/2 nodes are available: 1 node(s) had untolerated taint {control-plane}, 1 node(s) had untolerated taint {unreachable}` |
| ~14:51 | `PodPendingTooLong` fires for 2 pods: vLLM and `cert-manager-cainjector` (confirmed 14:52:24) |
| 14:53:23 | Fix per runbook: start `k3s-agent-1` again |
| 14:53:31 | VM started |
| 14:56:28 | Node Ready, vLLM `1/1 Running` (model reload ~3 minutes) |
| 14:56:32 | Verified: API returns 200, service restored |
| 14:58 | `NodeNotReady` still firing. The node rebooted under a different name (FQDN → short name), so the cluster now had an extra node and the old Node object stayed NotReady |
| 14:59:23 | Stale Node object deleted; pods stuck Terminating cleaned up |
| ~15:00 | All alerts resolved |

## Impact

- vLLM inference **fully unavailable for ~16 minutes**.
- `cert-manager-cainjector` also down. Had it stayed down, CA bundles for the KServe webhooks would not be injected (see issues 4 and 5 in the technical doc).

## Root cause

**Direct cause**: a single worker node and a single vLLM replica. By design the control plane is tainted against workloads (the fix for issue 10). When the worker went down, no node could take over.

**What stretched the outage**:

| Phase | Duration | Why |
|-------|----------|-----|
| Waiting for eviction | ~5.5 min | Default `tolerationSeconds: 300`: pods wait 5 minutes after a node becomes unreachable |
| Nowhere to schedule | ~7 min | No second worker |
| Cold start | ~3 min | After the node returned, vLLM pulled its image and loaded and compiled the model again |

## Detection

- The custom `VLLMDown` (2 min) and `NodeNotReady` (1 min) alerts fired within about 2 minutes.
- Built-in rules were slower: `TargetDown` waits 10 minutes, `KubeletInstanceUnreachable` 15 minutes. This is why service-specific alerts are worth writing.
- **Alert storm**: one root cause (one machine down) fired about 20 alerts, including `TargetDown` × 3, `KubePodNotReady` × 7, `KubeDeploymentReplicasMismatch` × 3 and `KubeDaemonSetMisScheduled` × 2. An on-call engineer could not see the root cause at a glance.

## What went well

- **Checking where monitoring runs before the drill**: Prometheus was on the node about to be stopped; moving it to the infra node first is the only reason this drill produced any alerts.
- Alert labels, the runbook and `kubectl get events` confirmed the root cause within a minute.
- Following the runbook, the fix was "bring the node back", not "remove the control-plane taint". The latter would get vLLM running immediately but let inference load starve cluster management.

## What could be better

1. **No redundancy**: one worker, one replica; any single machine failure is a full outage.
2. **Platform components are single points too**: cert-manager lived only on the worker. Monitoring was considered beforehand; other platform components were not.
3. **Eviction waits too long**: the 300 s default is too long for an inference service.
4. **Alert storm**: no Alertmanager inhibition or grouping.
5. **Node name not pinned**: k3s uses the machine's hostname as the node name. After the reboot the hostname changed from the FQDN to the short name, creating a new Node object and leaving the old one NotReady: the alert could not resolve and pods bound to the old node stayed Terminating. For a StatefulSet (a database, say), the replacement pod would be blocked from starting.
6. **External IP changes**: after the restart the VM's external IP changed from 34.81.154.216 to 35.194.207.121, breaking the Ansible inventory and SSH config.

## Action items

| # | Action | Addresses | Status |
|---|--------|-----------|--------|
| 1 | Pin the node name with `--node-name` when Ansible installs k3s | 5 | Open |
| 2 | Add "check for and delete stale Node objects" to the runbook | 5 | ✅ Done |
| 3 | Set `tolerationSeconds: 30` on vLLM for `not-ready` and `unreachable` | 3 | Open |
| 4 | Alertmanager inhibition: while `NodeNotReady` fires, suppress pod and target alerts from that node; group by node | 4 | Open |
| 5 | Pin cert-manager, the KServe controller and other platform components to the infra node | 2 | Open |
| 6 | Production design: at least 2 workers, 2 vLLM replicas, a PodDisruptionBudget and topologySpreadConstraints | 1 | Design recommendation |
| 7 | Cache the model on the node or a PVC to cut cold start | Cold start | Open |
| 8 | Use a static external IP, or a gcloud-based dynamic inventory | 6 | Open |

## Evidence

- `docs/img/12-vllm-evicted-pending.png`: old pod Terminating, new pod Pending
- `docs/img/13-alerts-node-down.png`: `NodeNotReady` firing
- `docs/img/13b-alert-storm.png`: the alert storm
- `docs/img/14-vllm-pending.png`: the `FailedScheduling` reason
- `docs/img/14b-alert-pending-too-long.png`: `PodPendingTooLong` (vLLM and cert-manager)
- `docs/img/15-vllm-recovery.png`: Pending → ContainerCreating → Running
- `docs/img/15a-stale-node.png`: three nodes after the reboot
- `docs/img/15b-alerts-all-green.png`: all alerts resolved
- `chaos/postmortems/node-down-timeline.txt`: times recorded live during the drill
