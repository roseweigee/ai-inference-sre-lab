# GPU 節點：AWS 作為 GCP 配額的替代方案

> 狀態：Terraform 已支援（`gpu_agent_count`，預設 0）；**尚未建立**，需要先申請 AWS 配額。

GCP 的 L4 配額還在等。AWS 的 `g6.xlarge` 也是 **1 張 NVIDIA L4（24 GB）**，跟原本的 GCP G2 計畫是同一張卡，所以 `ansible/playbooks/gpu-node.yml`、`k8s/gpu/`、`k8s/kserve/vllm-gpu-isvc.yaml` 都能直接用（節點標籤一樣是 `accelerator=nvidia-l4`）。

## 步驟

1. 申請配額：AWS Console → Service Quotas → EC2 →
   「All G and VT Spot Instance Requests」（用 Spot 時）或「Running On-Demand G and VT instances」，在 ap-northeast-1 申請 **≥ 4 vCPU**（g6.xlarge 是 4 vCPU）。新帳號預設通常是 0。
2. 核准後：`terraform.tfvars` 加 `gpu_agent_count = 1` → `make aws-plan aws-apply inventory-aws`
3. `make cluster gpu-node gpu-smoke gpu-serve`
4. 照原本的 `chaos/runbooks/RUNBOOK-GPU-PENDING.md` 做演練。

**成本提醒**：GPU 節點是整個 lab 最貴的資源，測完立刻把 `gpu_agent_count` 改回 0 再 apply。

## 實測紀錄

- [ ] 配額申請日期／核准日期：
- [ ] `nvidia-smi` 截圖：
- [ ] GPU 與 CPU 推論比較（tokens/s、p95、每百萬 token 成本，用 finops/cost_per_token.py）：
