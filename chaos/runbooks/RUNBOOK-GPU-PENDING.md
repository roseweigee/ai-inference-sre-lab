# Runbook: GPU workload stuck in Pending

## 1. Read the scheduler's reason
```bash
kubectl -n <ns> describe pod <pod> | sed -n '/Events/,$p'
```
| Message | Meaning | Go to |
|---------|---------|-------|
| `Insufficient nvidia.com/gpu` | No node has enough free GPUs | 2 |
| `untolerated taint {nvidia.com/gpu: present}` | Pod lacks the GPU toleration | fix the spec |
| `didn't match Pod's node affinity/selector` | Label missing on node or typo in selector | `kubectl get nodes --show-labels` |

## 2. Does the node advertise GPUs at all?
```bash
kubectl get node <gpu-node> -o jsonpath='{.status.allocatable.nvidia\.com/gpu}'
```
- `1` (or more) → capacity problem: the request is too large, or another pod holds the GPU.
  `kubectl get pods -A -o wide --field-selector spec.nodeName=<gpu-node>`
- empty / `0` → the GPU stack is broken. Go to 3.

## 3. Check the GPU operator stack, bottom-up
```bash
kubectl -n gpu-operator get pods
```
Order matters — each layer depends on the one before:
1. `nvidia-driver-daemonset` — driver loaded? `kubectl -n gpu-operator logs <pod>` (kernel mismatch is common after a node image change)
2. `nvidia-container-toolkit-daemonset` — containerd configured? On k3s check the paths in `k8s/gpu/gpu-operator-values.yaml`
3. `nvidia-device-plugin-daemonset` — this is what advertises `nvidia.com/gpu`
4. `nvidia-operator-validator` — overall health

## 4. Mitigate
- Request too large → lower `nvidia.com/gpu` or add a node.
- GPU held by a stuck pod → delete it, confirm the allocatable count recovers.
- Driver failed → restart the driver daemonset pod; if it fails again, check `uname -r` against supported kernels.

## 5. Verify
- `make gpu-smoke` prints the `nvidia-smi` table.
- Grafana: `DCGM_FI_DEV_GPU_UTIL` reports again.
