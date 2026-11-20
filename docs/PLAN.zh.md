# 執行計畫（兩個週末）

## 週末一：第 1–3 層（大部分是把現有 lab 串起來）

- [ ] `infra/gcp-create.sh`：開 1 台 server、1 台 agent（c3d-standard-8 Spot）
- [ ] `make cluster`：Ansible 裝 k3s，agent 加入叢集
- [ ] `make stack`：裝 kube-prometheus-stack、Loki、Vault（dev）、KServe
- [ ] 把之前 kind／OpenShift AI lab 用的 vLLM CPU image 和模型填進 `k8s/kserve/vllm-isvc.yaml`
- [ ] Vault 存 API key，用 Ansible 讀出來建成 K8s Secret，驗證沒帶 token 時回 401
- [ ] Grafana 能看到 vLLM 指標和節點 CPU
- [ ] 截圖存到 `docs/img/`

## 週末二：第 4–5 層

- [ ] `bench/perf/check-counters.sh`：先確認 VM 上拿得到哪些硬體計數器
- [ ] 跑 `bench/experiments.sh`：比較執行緒數、CPU pinning、NUMA 設定
- [ ] 壓測期間在節點上跑 perf stat，有支援的話也跑 AMD uProf
- [ ] 把結果整理成 `docs/benchmark-report.md`（表格加結論）
- [ ] `make drill-oom`：重現 OOM，照 runbook 處理，寫 postmortem
- [ ] 練習 `ansible/playbooks/upgrade.yml`、`decommission.yml`（rolling upgrade、節點下線）
- [ ] 推到 GitHub，README 的 Results 填入實際數據

## 現在就做：申請 GPU 配額（審核要時間）

- [ ] GCP Console → IAM 與管理 → 配額：`GPUS_ALL_REGIONS` ≥ 1，所在區域的 `PREEMPTIBLE_NVIDIA_L4_GPUS` ≥ 1
- [ ] 確認區域有 L4：`gcloud compute accelerator-types list --filter="name=nvidia-l4"`

## 第二階段：GPU 節點（配額下來之後）

- [ ] `infra/gcp-create-gpu.sh` 開 G2（L4）Spot VM，加進 inventory 的 `[gpu_agents]`
- [ ] `make cluster` 讓它加入叢集，`make gpu-node` 安裝 GPU operator
- [ ] `make gpu-smoke`：在 pod 裡看到 nvidia-smi
- [ ] `make gpu-serve`：vLLM 跑在 GPU 上，用同一個壓測腳本比較 CPU 和 GPU
- [ ] Grafana 加 GPU 使用率、顯存面板（DCGM 指標）
- [ ] `make drill-gpu-pending`：照 runbook 排查 GPU pod 卡在 Pending
- [ ] 用完馬上執行 `infra/gcp-destroy.sh`，GPU 機器很貴

## 完成後才寫進履歷

完成一層打勾一層，只寫實際跑過的部分。

面試可講的故事線：
1. 節點生命週期全部用 Ansible 自動化（建立、加入、升級、下線）
2. 推論服務的 API key 不寫死，從 Vault 取得
3. 用數據說明在 EPYC 上怎麼調校 vLLM，以及在雲端 VM 上量測的限制
4. OOM 演練對照 Kyndryl 實際處理過的 SMS 平台案例（15 分鐘找出缺少 resource limits 的問題）
