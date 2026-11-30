# ai-inference-sre-lab 技術文件

[English](TECHNICAL.en.md) · 最後更新：2026-11-30 · 作者：Rhosyn Wei

在 GCP 的 AMD EPYC 機器上，從零建置一套 LLM 推論平台：Ansible 自動化建叢集、KServe 部署 vLLM、Vault 管理金鑰、Prometheus/Grafana/Loki 監控，並用壓測找出容量上限。接著加上告警與 SLO，並實際執行兩次故障演練（OOM、節點故障），照 runbook 處理並撰寫 postmortem。建置過程中實際遇到並解決 10 個問題。

## 目錄

1. [專案目的](#1-專案目的)
2. [架構總覽](#2-架構總覽)
3. [環境與版本](#3-環境與版本)
4. [建置流程](#4-建置流程)
5. [驗證結果](#5-驗證結果)
6. [壓測與容量分析](#6-壓測與容量分析)
7. [踩坑紀錄](#7-踩坑紀錄)
8. [SRE 維運：告警、SLO 與故障演練](#8-sre-維運告警slo-與故障演練)
9. [已知限制與後續規劃](#9-已知限制與後續規劃)

---

## 1. 專案目的

這個 lab 的目的是用一套「真的在運作」的系統，證明我具備 SRE、Platform Engineer 與 AI 基礎設施職缺需要的實作能力，而不只是會把元件裝起來。

### 為什麼做

我有 2 年以上在銀行建置與維運 OpenShift / Kubernetes 的經驗（7 個離線叢集），加上 8 年 Java 後端開發。但對照 SRE 與 AI 基礎設施職缺，有幾個缺口是工作上沒有機會碰到的：

- **AI 推論服務的維運**：模型如何上線、如何監控、容量上限在哪裡
- **用程式碼管理節點生命週期**：建置、加入、升級、下線都用 Ansible 自動化
- **效能分析**：用實際數據找出瓶頸，而不是猜
- **公有雲實作**：過去的銀行專案都是地端（on-prem）環境

### 要證明的能力

| 能力 | 在這個 lab 怎麼證明 |
| --- | --- |
| 基礎設施自動化 | Ansible 從零建置 k3s 叢集，playbook 可重複執行 |
| AI 推論服務 | 用 KServe 部署 vLLM，提供 OpenAI 相容 API |
| 安全與密鑰管理 | API key 存在 Vault，由 Ansible 同步成 K8s Secret，沒帶 key 的請求回 401 |
| 可觀測性 | Prometheus、Grafana、Loki 同時收集節點指標與 vLLM 應用程式指標 |
| 容量規劃 | 壓測併發數 1 到 32，找出吞吐量上限與延遲開始惡化的膝點 |
| 排錯能力 | 建置過程遇到 10 個真實問題，完整記錄症狀、根因、排查與解法（第 7 節） |
| 事故處理 | 告警與 SLO 錯誤預算；實際執行 OOM 與節點故障演練，照 runbook 處理並撰寫 postmortem（第 8 節） |

### 範圍

- 完成：第 1 到 5 關（佈建、推論服務、監控、壓測），以及 SRE 維運層（告警與 SLO、control plane 隔離、infra 節點、OOM 與節點故障演練）
- 尚未完成：SLO 燒耗率演練、CPU 綁定實驗、perf / AMD uProf 分析、GPU 節點（見第 9 節）
- 這是自學 lab，不是正式環境：Vault 使用 dev 模式、叢集只有一個 control plane

---

## 2. 架構總覽

所有元件都跑在同一個 k3s 叢集裡，本機只負責下指令與壓測，沒有任何服務對外公開。

![系統架構](img/architecture.zh.png)

- **金鑰路徑**：Ansible 在 Vault 產生 API key，再讀回來建成 K8s Secret；vLLM 從 Secret 讀 key。Vault 短暫停機不影響正在運作的 vLLM。
- **推論**：KServe 以 RawDeployment 模式建立一般的 Deployment 與 Service，不需要 Knative 與 Istio。
- **節點分工**：`k3s-server` 是 control plane，並兼任 infra 節點（放監控）；它加了 taint，不接受 vLLM 這類業務負載。`k3s-agent-1` 是 worker，跑 vLLM（見 8.2）。
- **可觀測性**：Prometheus 透過 PodMonitor 抓 vLLM 的 `/metrics`，另外抓 node-exporter 的節點指標；Promtail 把 pod log 送進 Loki；Grafana 同時查兩邊。
- **存取**：Grafana、vLLM、Vault 都只用 `kubectl port-forward` 從本機連入；防火牆只開 SSH（22）與 API server（6443）給本機 IP。

### Repo 結構

| 路徑 | 內容 |
| --- | --- |
| `infra/` | 開關 GCP Spot 機器與防火牆的腳本（含 GPU 版） |
| `ansible/playbooks/` | `site.yml` 建叢集、`deploy-stack.yml` 部署平台、`vault-secret.yml` 同步金鑰、`upgrade.yml` / `decommission.yml` 節點生命週期、`profile.yml` 效能分析 |
| `k8s/` | InferenceService、PodMonitor、Helm values（監控、Loki、Vault、GPU operator） |
| `bench/` | 壓測腳本、綁定實驗、perf / uProf 腳本、結果 CSV |
| `chaos/` | 故障情境、runbook、事後檢討範本 |
| `docs/` | 本文件、證據（`evidence/`）、截圖（`img/`） |
| `Makefile` | `cluster`、`stack`、`bench`、`profile`、`drill-oom`、`upgrade` 等快捷指令 |

---

## 3. 環境與版本

兩台 GCP Spot 機器（各 4 實體核心 / 8 vCPU、31 GiB 記憶體）組成 k3s 叢集，從本機 Mac 用 Ansible 與 Helm 遠端部署。

### 基礎設施

| 項目 | 內容 |
| --- | --- |
| 雲端 | GCP，zone `asia-east1-b`（台灣） |
| 機型 | `c3d-standard-8` × 2，Spot，被收回時刪除 |
| CPU | AMD EPYC 9B14（Genoa），1 socket、4 實體核心、每核 2 執行緒 = 8 vCPU |
| 記憶體 | 31.3 GiB（可配置） |
| 硬碟 | 60 GB |
| 作業系統 | Ubuntu 24.04 LTS（Python 3.12） |
| 節點 | `k3s-server`（10.140.0.2，含 control plane）、`k3s-agent-1`（10.140.0.3） |

### 平台元件

| 元件 | 版本 | 說明 |
| --- | --- | --- |
| k3s | v1.30.6+k3s1 | 關閉內建 traefik |
| kube-prometheus-stack | chart 93.4.1（operator v0.95.2） | Prometheus、Alertmanager、Grafana、node-exporter |
| Loki | chart 7.7.0（Loki 3.6.20） | SingleBinary 模式，檔案儲存 |
| Promtail | chart 6.17.1（3.5.1） | 收集 pod log |
| Vault | chart 0.34.1（Vault 2.0.4） | dev 模式，只供 lab 使用 |
| cert-manager | v1.16.2 | KServe webhook 憑證 |
| KServe | v0.14.1 | RawDeployment 模式，關閉 ModelMesh |

### 推論服務

| 項目 | 設定 |
| --- | --- |
| Image | `vllm/vllm-openai-cpu:v0.24.0-x86_64`（官方 x86 CPU 版，需 AVX-512） |
| 模型 | `Qwen/Qwen2.5-0.5B-Instruct`（權重 0.92 GiB），`max-model-len` 2048 |
| 資源 | requests 4 CPU / 8 GiB，limits 6 CPU / 12 GiB |
| KV cache | `VLLM_CPU_KVCACHE_SPACE=4`（GiB） |
| 執行緒綁定 | `VLLM_CPU_OMP_THREADS_BIND=auto` |
| 共享記憶體 | `/dev/shm` 掛載 2 GiB 記憶體型 emptyDir |
| 驗證 | `--api-key`，金鑰來自 Secret `vllm-api-key`（由 Vault 同步） |

### 本機工具

macOS、gcloud CLI、Ansible（Homebrew ansible 15.0.0，ansible-core 2.22）、kubectl、Helm、Python 虛擬環境（httpx，用於壓測）。

---

## 4. 建置流程

整套環境可以在約 1 小時內從零重建：開機器用腳本，建叢集與部署用 Ansible，每一關都有明確的驗收標準。

### 第 0 關：本機與 GCP 準備

```bash
brew install --cask google-cloud-sdk
brew install ansible kubectl helm
ls ~/.ssh/id_ed25519.pub || ssh-keygen -t ed25519

gcloud auth login
gcloud projects create <唯一的專案 ID> --name="rhosyn-sre-lab"
gcloud config set project <唯一的專案 ID>
gcloud billing accounts list
gcloud billing projects link <唯一的專案 ID> --billing-account=<ACCOUNT_ID>
gcloud services enable compute.googleapis.com

ansible-galaxy collection install -r ansible/requirements.yml
```

**驗收**：`gcloud projects list` 看得到專案，Compute Engine API 啟用成功。另在 Billing 設定每月預算警示。

### 第 1 關：開機器

```bash
gcloud compute machine-types list --filter="name=c3d-standard-8" \
  --zones=asia-east1-a,asia-east1-b,asia-east1-c
./infra/gcp-create.sh
```

腳本會建立兩台 Spot VM、內部互通的防火牆規則，以及只開放本機 IP 的 SSH（22）與 API server（6443）規則，最後印出外部 IP 與內部 IP。

**驗收**：兩台機器都有 IP。

### 第 2 關：Ansible 連線

把 IP 填入 `ansible/inventory/hosts.ini`：

```ini
[server]
k3s-server ansible_host=<外部 IP> private_ip=10.140.0.2

[agents]
k3s-agent-1 ansible_host=<外部 IP> private_ip=10.140.0.3
```

```bash
ANSIBLE_CONFIG=ansible/ansible.cfg ansible -i ansible/inventory/hosts.ini k3s -m ping
```

**驗收**：兩台都回 `"ping": "pong"`。

### 第 3 關：建立 k3s 叢集

```bash
make cluster      # 基本套件 → 關閉 swap → 裝 k3s server → 讀取 token → agent 加入 → 等待節點 Ready
make kubeconfig   # 把 kubeconfig 抓回本機，並改成指向外部 IP
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide
```

**驗收**：兩個節點都是 `Ready`。

### 第 4 關：部署平台與推論服務

```bash
make stack
```

依序安裝：

1. kube-prometheus-stack → Loki → Promtail（監控）
2. Vault（dev 模式）
3. cert-manager → KServe CRD → KServe controller（RawDeployment，失敗時自動重試）
4. `vault-secret.yml`：port-forward Vault → 沒有金鑰就產生一組 40 字元的隨機 key 寫入 Vault → 用 Vault HTTP API 讀回 → 建成 K8s Secret
5. 套用 vLLM InferenceService 與 PodMonitor，等待 Ready（最多 15 分鐘）

**驗收**：

```bash
helm list -A                      # 7 個 release 都是 deployed
kubectl -n llm get pods,isvc      # vllm-cpu READY True，pod 1/1 Running
kubectl -n llm get secret vllm-api-key
```

第一次啟動時，vLLM 會下載 1.75 GB 的 image（約 37 秒）與 0.92 GiB 的模型（約 16 秒），再花 1 到 3 分鐘編譯與暖機（`Warming up model for the compilation`），看到 `Application startup complete.` 才算啟動完成。

### 第 5 關：驗證與壓測

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r bench/requirements.txt

kubectl -n llm port-forward svc/vllm-cpu-predictor 18080:80 >/dev/null 2>&1 &
export VLLM_URL=http://127.0.0.1:18080
export VLLM_API_KEY=$(kubectl -n llm get secret vllm-api-key -o jsonpath='{.data.api-key}' | base64 -d)

curl -s -o /dev/null -w "%{http_code}\n" $VLLM_URL/v1/models                    # 預期 401
curl -s $VLLM_URL/v1/models -H "Authorization: Bearer $VLLM_API_KEY"            # 預期看到模型名稱

make bench                                                                       # 併發 1, 2, 4, 8
python3 bench/loadtest.py --concurrency 16,32 --requests 64 --out bench/results/baseline.csv
```

**驗收**：沒帶 key 回 401、帶 key 看得到 `Qwen/Qwen2.5-0.5B-Instruct`、壓測 0 錯誤。

### 收尾

```bash
./infra/gcp-destroy.sh    # 刪除機器與防火牆規則，停止計費
```

---

## 5. 驗證結果

金鑰路徑（Vault → Ansible → K8s Secret → vLLM）、應用程式指標、節點指標三條線都已驗證可用。

### 5.1 API 金鑰驗證

| 請求 | 結果 | 代表 |
| --- | --- | --- |
| `GET /v1/models`，不帶 key | `401` | vLLM 有啟用 API key 驗證 |
| `GET /v1/models`，帶 Secret 裡的 key | `200`，模型 `Qwen/Qwen2.5-0.5B-Instruct` | Vault 產生的 key 正確傳到 vLLM |

這個測試第一次跑的時候拿到的是錯誤的成功結果，原因見第 7 節的坑 9。

### 5.2 下載 image 與模型的痕跡

Node Exporter 儀表板上，09:40（UTC）的網路接收衝到約 200 Mb/s、磁碟寫入衝到約 80 MB/s，就是 vLLM image 與模型權重的下載。之後網路與磁碟都回到接近 0。

![Node Exporter：磁碟與網路尖峰](img/04-node-disk-network.png)

### 5.3 vLLM 啟動時的資源變化

同一個時間點，CPU 出現短暫尖峰（模型編譯與暖機），記憶體（主要是 page cache）從約 4 GiB 增加到約 20 GiB 後持平。

![Node Exporter：vLLM 啟動](img/04-node-startup.png)

### 5.4 vLLM 指標進入 Prometheus

在 Grafana Explore 查 `vllm:num_requests_running` 與 `rate(vllm:generation_tokens_total[1m])`，兩個查詢都有資料，標籤 `job="llm/vllm"` 證明是透過 PodMonitor 抓到的。

![Grafana Explore：vLLM 指標](img/04-vllm-metrics-scraped.png)

### 5.5 壓測時的 CPU 與記憶體

壓測期間，vLLM pod 的 CPU 從接近 0 升到 4.00 核後持平；記憶體則完全沒有變動，維持在約 7.5 GiB。瓶頸在 CPU，不在記憶體。

![k3s-server：壓測時的 CPU 與記憶體](img/05-node-pods-under-load.png)

| Pod | CPU 使用 | Requests | Requests % | Limits | Limits % |
| --- | --- | --- | --- | --- | --- |
| `vllm-cpu-predictor-78449c779f-md8xd` | 4.00 | 4 | 100% | 6 | 66.7% |

![CPU Quota](img/05-cpu-quota-under-load.png)

---

## 6. 壓測與容量分析

單一副本的吞吐量上限約 290 tokens/s。併發 4 以內幾乎是免費的加速，超過 16 之後多出來的請求只是在排隊。全部 352 個請求 0 錯誤。

![吞吐量與延遲](img/benchmark-capacity.zh.png)

| 併發數 | p50 延遲（秒） | p95 延遲（秒） | 每秒 token 數 | 每秒請求數 |
| --- | --- | --- | --- | --- |
| 1 | 4.514 | 4.648 | 28.09 | 0.219 |
| 2 | 4.665 | 4.753 | 54.73 | 0.428 |
| 4 | 4.755 | 4.833 | 107.5 | 0.84 |
| 8 | 5.653 | 5.797 | 180.52 | 1.41 |
| 16 | 7.919 | 8.004 | 258.18 | 2.017 |
| 32 | 14.111 | 14.152 | 289.77 | 2.264 |

### 壓測期間的 vLLM 即時指標

同一段時間在 Grafana Explore 看 vLLM 自己回報的指標，跟壓測腳本的數字互相印證：

- 綠線 `vllm:num_requests_running`：同時在處理的請求數。18:14 那波最高約 32，18:18 的補跑約 8，跟壓測設定的併發數一致。
- 黃線 `rate(vllm:generation_tokens_total[1m])`：每秒產生的 token 數。18:06 到 18:12 隨併發 1 → 2 → 4 → 8 一階一階往上爬（約 28 → 55 → 110 → 150），18:14 併發 16 / 32 時衝到約 270，接近壓測測到的上限 290。
- 黃線峰值比壓測腳本的數字略低，因為 `rate(...[1m])` 是一分鐘平均，每一輪壓測時間比一分鐘短，峰值會被攤平。

![Grafana Explore：壓測期間的 vLLM 請求數與 token 產生速率](img/06-vllm-metrics-during-bench.png)

### 壓測方法

- 工具：`bench/loadtest.py`（Python asyncio + httpx），呼叫 OpenAI 相容的 `/v1/completions`
- 請求：固定 prompt、`max_tokens=128`、`temperature=0`，讓每個請求的工作量一致
- 組合：併發 1、2、4、8 各 40 個請求；16、32 各 64 個請求
- 記錄：p50 / p95 延遲、每秒 token 數、每秒請求數、錯誤數，寫入 CSV

### 每次併發加倍的邊際效益

| 併發變化 | 吞吐量倍數 | p50 延遲變化 | 解讀 |
| --- | --- | --- | --- |
| 1 → 2 | ×1.95 | +3% | 幾乎線性成長 |
| 2 → 4 | ×1.96 | +2% | 幾乎線性成長 |
| 4 → 8 | ×1.68 | +19% | 開始付出代價 |
| 8 → 16 | ×1.43 | +40% | 代價快速增加 |
| 16 → 32 | ×1.12 | +78% | 已飽和，多出的請求在排隊 |

併發 1 到 4 之間是 vLLM continuous batching 的效果：多個請求合成一批一起算，吞吐量翻倍，每個人等的時間幾乎不變。每一級的 p95 與 p50 只差 0.04 到 0.15 秒，沒有長尾。

### 可重現性

另外用併發 8、請求 80 個重跑一次（label `capture`），得到 181.15 tokens/s、p50 5.656 秒，與 baseline 的 180.52 tokens/s、p50 5.653 秒相差不到 0.5%，結果穩定可重現。

### 為什麼 CPU 卡在 4 核

壓測時 vLLM 的 CPU 使用停在 4.00 核：剛好用滿 requests（4），卻只用了 limits（6）的 66.7%。假設是 vLLM 的 `auto` 綁定只把 OpenMP 執行緒放在實體核心上。`lscpu` 證實這台機器就是 4 個實體核心：

```text
Model name:          AMD EPYC 9B14
Thread(s) per core:  2
Core(s) per socket:  4
Socket(s):           1
```

下一步用 `bench/experiments.sh` 比較 `auto`、`0-3`、`0-7`（含超執行緒），驗證超執行緒對吞吐量是加分還是扣分。

### 容量建議

- 若 SLO 是 p95 < 5 秒：單一副本最多承接 4 個併發（實測 p95 4.83 秒；併發 8 已是 5.80 秒）
- 若可接受 p95 約 8 秒：約 16 個併發（實測 p95 8.00 秒）
- 超過這個量應該水平擴充副本，而不是繼續增加單一副本的流量。記憶體不是瓶頸，加記憶體沒有幫助。

---

## 7. 踩坑紀錄

第一次在真實機器上建置就遇到 10 個問題，其中 4 個的第一個假設是錯的，靠證據重新縮小範圍才找到根因。

### 總覽

| # | 問題 | 根因 | 解法 |
| --- | --- | --- | --- |
| 1 | 啟用 Compute API 回 PERMISSION_DENIED | 專案其實沒建立（ID 全球唯一） | 換一個不會撞名的專案 ID |
| 2 | Ansible 回 `hostname contains invalid characters` | inventory 還是範例佔位字；zsh 不認 `#` 註解 | 填入真實 IP；不貼註解 |
| 3 | 新版 ansible-core 不接受 `stdout_callback = yaml` | yaml callback 已從新版移除 | 改用 `callback_result_format = yaml` |
| 4 | KServe 安裝失敗：`unable to parse bytes as PEM block` | ModelMesh webhook 的 CA 還沒被注入 | 加重試（只解決一半） |
| 5 | 重試 5 次全部失敗 | Helm server-side apply 與 cert-manager 搶 `caBundle` 欄位 | 關掉用不到的 ModelMesh |
| 6 | playbook 裡同一組設定出現兩次 | 非冪等的修改指令被執行了兩次 | 刪掉重複項 |
| 7 | 讀 Vault 失敗：缺 `hvac` | Homebrew 的 Ansible 環境裝不了套件 | 改用 Vault HTTP API，拿掉依賴 |
| 8 | vLLM CrashLoopBackOff | `VLLM_CPU_OMP_THREADS_BIND="all"` 不是合法值 | 改成 `auto` |
| 9 | 沒帶 key 居然回 200 | 本機 8080 被別的服務佔用，打錯對象 | 改用 `127.0.0.1:18080` |
| 10 | 推論服務跑到 control plane 節點 | k3s 預設不阻止一般 pod 排到 server | ✅ 已修正：加 taint，並將監控固定到 infra 節點 |

### 坑 1：GCP 專案其實沒建起來

- **症狀**：`gcloud services enable compute.googleapis.com` 回 `PERMISSION_DENIED: Project 'rhosyn-sre-lab' not found`。
- **排查**：`gcloud projects list` 裡沒有這個專案。
- **根因**：GCP 專案 ID 全球唯一，`rhosyn-sre-lab` 建立時就失敗了，但沒注意到錯誤訊息。
- **解法**：改用 `rhosyn-sre-lab-2611`，建立後先用 `gcloud projects list` 確認，再綁帳單與啟用 API。
- **學到**：每一步做完就驗證結果，不要假設前一步成功了。

### 坑 2：inventory 佔位字與 zsh 註解

- **症狀**：`zsh: no such file or directory: ...`，接著 Ansible 回 `Failed to connect to the host via ssh: hostname contains invalid characters`。
- **根因**：兩個問題疊在一起。macOS 的 zsh 預設不支援互動式 `#` 註解，註解裡的 `<...>` 被當成重導向；而 `hosts.ini` 還是 `<SERVER_PUBLIC_IP>` 等範例文字。
- **解法**：用 `gcloud compute instances list` 查出外部與內部 IP，用 heredoc 一次寫好 inventory。

### 坑 3：新版 ansible-core 移除 yaml callback（預先修正）

- **發現**：`ansible -m ping` 的警告顯示 ansible-core 是 2.22。舊寫法 `stdout_callback = yaml` 依賴已移除的 community.general yaml callback，跑 playbook 時會失敗。ad-hoc 的 ping 剛好不讀這個設定，所以沒出事。
- **解法**：在跑 `make cluster` 之前改成內建的 `callback_result_format = yaml`，並加上 `interpreter_python = auto_silent` 關掉 Python 直譯器警告。

### 坑 4：KServe 安裝失敗：ModelMesh webhook 的憑證時間差

- **症狀**：`make stack` 在「KServe controller」失敗，14 個 ClusterServingRuntime 都回 `failed calling webhook "servingruntime.modelmesh-webhook-server.default": ... unable to load root certificates: unable to parse bytes as PEM block`。
- **假設**：KServe 的 webhook 需要 cert-manager 的 cainjector 先把 CA 寫進 `caBundle`。Helm 在同一次安裝裡立刻建立 ClusterServingRuntime，CA 還沒寫好。
- **第一次解法**：在 playbook 加上 `retries: 5`、`delay: 20`、`until: kserve_install is succeeded`。
- **結果**：仍然失敗，見坑 5。

### 坑 5：重試永遠不會成功：server-side apply 欄位衝突

- **症狀**：重試 5 次全部失敗。但另外查 webhook 的 `caBundle`，長度 1720 字元，base64 解碼後是正常的 `-----BEGIN CERTIFICATE-----`。
- **排查**：`helm -n kserve history kserve` 看每個 revision 的失敗原因。revision 1 是 PEM 錯誤，revision 2 到 7 全部是另一個錯誤：

```text
conflict occurred while applying object /modelmesh-servingruntime.serving.kserve.io ...
Apply failed with 1 conflict: conflict with "cert-manager-cainjector" ... .clientConfig.caBundle
```

- **根因**：Helm 用 server-side apply，每個欄位都有管理者。cainjector 寫入 `caBundle` 後成為該欄位的管理者，Helm 重試時又想覆蓋同一欄位，API server 拒絕。第一次是時間差，之後是設計上的衝突，重試再多次也沒用。
- **解法**：這個 lab 用 RawDeployment 加自訂 vLLM 容器，用不到 ModelMesh。`helm uninstall kserve`、刪除殘留的 `modelmesh-servingruntime.serving.kserve.io` webhook、在 values 加上 `kserve.modelmesh.enabled: false` 後重裝，一次成功。
- **學到**：第一個假設只對了一半。重試無效時要回頭看每次失敗的實際訊息，錯誤訊息本身改變了，就代表問題也變了。用不到的元件就不要裝，減少攻擊面也減少故障點。

### 坑 6：非冪等的修改指令

- **症狀**：用 `perl -0pi` 在 playbook 插入 `modelmesh: enabled: false`，結果出現兩組。
- **根因**：那行指令是「在某行後面插入」，執行兩次就插兩次。
- **解法**：用 `{2}` 比對兩組、只留一組，再用 `grep -n -B3 -A3` 確認。
- **學到**：自動化要冪等，這也是用 Ansible 而不是手寫指令的原因。

### 坑 7：Homebrew 的 Ansible 缺 `hvac`，而且裝不上

- **症狀**：`community.hashi_vault.vault_kv2_get` 載入失敗：`Failed to import the required Python library (hvac) on Mac's Python /opt/homebrew/Cellar/ansible/15.0.0/libexec/bin/python`。
- **嘗試**：那個環境沒有 `pip` 指令；改用 `python -m pip install hvac` 回 `OSError: No package metadata was found`，是 Homebrew 環境本身的套件 metadata 壞了。
- **解法**：不硬修 Homebrew 的環境，改成用 `ansible.builtin.uri` 直接呼叫 Vault KV v2 HTTP API（`GET /v1/secret/data/vllm`，取 `json.data.data.api_key`）。寫入本來就是這樣做，現在讀寫一致，也少了一個依賴。
- **學到**：環境問題不一定要修環境，有時候拿掉依賴更穩。

### 坑 8：vLLM CrashLoopBackOff：執行緒綁定參數錯誤

- **症狀**：pod 不斷重啟，readiness probe 回 `connection refused`。最外層 log 只有 `RuntimeError: Engine core initialization failed. See root cause above.`。
- **第一個假設**：`/dev/shm` 太小（預設 64 MB）。先加上 2 GiB 的 shm，這本來就是 vLLM CPU 模式應有的設定。
- **排查**：用 `grep "EngineCore"` 沒有結果，改抓錯誤關鍵字：

```bash
kubectl -n llm logs -l serving.kserve.io/inferenceservice=vllm-cpu --previous --tail=400 \
  | grep -iE "error|exception|shm|memory|killed" | grep -v 'File "' | head -30
```

找到真正的一行：

```text
(EngineCore pid=65) ERROR ... ValueError: invalid literal for int() with base 10: 'all'
```

- **根因**：設定的 `VLLM_CPU_OMP_THREADS_BIND="all"` 在 v0.24 不是合法值，只接受 `auto` 或核心範圍（例如 `0-5`）。
- **解法**：改成 `auto` 後 `kubectl apply`，新 pod 在 2 分 41 秒後變成 `1/1 Running`，舊 pod 自動消失。
- **學到**：多程序的服務要先把 log 過濾到子程序的 ERROR，最外層的錯誤只是結果。

### 坑 9：本機 port 衝突，打到錯的服務

- **症狀**：沒帶 key 居然回 `200`，而且模型名稱是 `qwen`、路徑是 `/mnt/models`，跟設定不符。`Forwarding from 127.0.0.1:8080` 還印在 curl 結果之後。
- **排查**：

```text
$ lsof -nP -iTCP:8080 -sTCP:LISTEN
kubectl  2348  ... IPv4 TCP 127.0.0.1:8080   ← 剛開的，連到 GCP
java    13680  ... IPv6 TCP *:8080            ← 本機另一個 Java 程式
kubectl 45256  ... IPv6 TCP [::1]:8080        ← 舊的 kind lab port-forward
```

- **根因**：`localhost` 在 macOS 優先解析成 IPv6 `::1`，請求打到舊的 port-forward，也就是本機 kind 叢集上沒有設 key 的 vLLM。
- **解法**：關掉舊的 port-forward，改用明確的 `127.0.0.1` 與沒人用的 18080。之後結果正確：不帶 key 回 401，帶 key 回 `Qwen/Qwen2.5-0.5B-Instruct`。
- **學到**：「看起來成功」不等於成功。驗證要同時檢查應該失敗的情況，這次就是因為「沒帶 key 應該回 401」這個負向測試才抓出問題。

### 坑 10：推論服務跑到 control plane 節點（已修正）

- **發現**：Grafana 選 `k3s-agent-1` 看不到 vLLM。`kubectl -n llm get pods -o wide` 顯示新的 pod 排在 `k3s-server` 上（第一個 pod 在 agent，重建後排到 server）。
- **風險**：壓測時 vLLM 吃掉 4 核，與 API server 同台機器。正式環境中推論流量會拖慢整個叢集的管理面。
- **根因**：k3s 預設不對 server 節點加 taint。
- **修正**：Ansible 建叢集時對 control plane 加上 `node-role.kubernetes.io/control-plane=:NoSchedule`（以 label 選取節點，因為 GCP 上 k3s 的節點名稱是 FQDN），再重啟 vLLM，讓它排到 agent。後續又把監控固定到 control plane，讓它兼任 infra 節點（見 8.2）。

### 其他小坑

- **`helm list -A` 是空的**：新開的終端機沒有 `export KUBECONFIG`，helm 不知道要連哪個叢集。Makefile 會自動設定，所以 `make stack` 本身沒受影響。
- **壓測腳本缺 `httpx`**：建立專案專用的 `.venv`，避開系統 Python。
- **Grafana 查詢寫錯模式**：把 `rate(...)` 貼進 Builder 模式的 Metric 欄位，被當成指標名稱；要切到 Code 模式才能寫 PromQL。

## 8. SRE 維運：告警、SLO 與故障演練

平台能跑之後，下一步是證明它出事時「看得到、修得好、學得到」：寫告警與 SLO、調整架構隔離，再刻意製造兩次故障，照 runbook 處理並寫 postmortem。

### 8.1 告警與 SLO

規則定義在 `k8s/observability/alerts.yaml`（PrometheusRule `lab-alerts`）。

**SLO**：95% 的請求在 5 秒內完成（30 天視窗，錯誤預算 5%）。依壓測結果，單一副本在併發 4 以內 p95 為 4.83 秒，符合這個目標。

| 告警 | 條件 | 嚴重度 |
| --- | --- | --- |
| `VLLMErrorBudgetFastBurn` | 1 小時與 5 分鐘視窗同時以 14.4 倍速度消耗錯誤預算 | critical |
| `VLLMErrorBudgetSlowBurn` | 6 小時與 30 分鐘視窗同時以 6 倍速度消耗 | warning |
| `VLLMDown` | Prometheus 抓不到 vLLM 超過 2 分鐘 | critical |
| `VLLMRequestsQueueing` | 有請求排隊超過 2 分鐘（單一副本已飽和） | warning |
| `PodOOMKilled` | 容器因 OOM 被終止且 10 分鐘內有重啟 | critical |
| `NodeNotReady` | 節點 NotReady 超過 1 分鐘 | critical |
| `PodPendingTooLong` | pod Pending 超過 5 分鐘（沒有節點放得下） | warning |

燒耗率告警採用 Google SRE Workbook 的多視窗做法：長視窗確認問題夠嚴重，短視窗確認問題仍在發生，避免已經恢復還持續告警。每條告警都附 runbook 路徑。

### 8.2 架構調整：隔離與 infra 節點

| 調整 | 做法 | 理由 |
| --- | --- | --- |
| 推論服務離開 control plane（修正坑 10） | control plane 加 `NoSchedule` taint，以 label 選取節點（GCP 上 k3s 的節點名稱是 FQDN） | vLLM 會吃滿 4 核，不能和 API server 搶資源 |
| 監控固定到 control plane（兼任 infra 節點） | Prometheus、Grafana、Alertmanager、kube-state-metrics、operator 加上 nodeSelector 與 toleration | 演練前檢查發現 Prometheus 與 Grafana 跑在唯一的 worker 上：worker 掛掉時，負責告警的監控會一起消失 |

原生 Kubernetes 沒有內建的 infra node 角色（那是 OpenShift 的規範），這裡以 label、taint 與 toleration 實作同樣的概念。lab 只有兩台機器，所以由 control plane 兼任；正式環境應獨立出 infra 節點。

![vLLM 搬到 worker 節點](img/07-vllm-moved-to-agent.png)

### 8.3 演練一：記憶體 limit 過小（OOM）

部署一個 limit 128Mi、實際需要 300MB 的服務。

| 指標 | 結果 |
| --- | --- |
| 偵測 | 約 1 分鐘，`PodOOMKilled` 觸發 |
| 根因確認 | `Exit Code: 137`、limit 128Mi 對上程式需求 300M |
| 修復 | limit 依實測用量加約 25% 緩衝，調為 384Mi |
| 從確認告警到恢復 | 約 3 分鐘 |

![OOMKilled 與 CrashLoopBackOff 反覆](img/08-oom-crashloop.png)

![PodOOMKilled 告警觸發](img/09-alert-oom-firing.png)

![修復後：Running、0 次重啟、用量 300Mi](img/10-oom-fixed.png)

**學到**：只有「已經 OOM」的告警，沒有「記憶體接近 limit」的預警；告警綁 pod 名稱，pod 被換掉告警就自動解除，所以「告警解除」不等於「問題解決」。完整內容見 [postmortem](../chaos/postmortems/2026-11-30-oom-drill.zh-TW.md)。

### 8.4 演練二：唯一的 worker 節點故障

模擬 Spot 機器被回收，關閉 `k3s-agent-1`。

| 指標 | 結果 |
| --- | --- |
| 服務中斷 | 約 16 分鐘 |
| 偵測 | 約 2 分鐘，`NodeNotReady` 與 `VLLMDown` 觸發 |
| 中斷組成 | 等待驅逐 5.5 分鐘（預設 300 秒）+ 無處可排 7 分鐘 + 模型冷啟動 3 分鐘 |
| 根因 | 只有一個 worker、一個副本；唯一存活的節點是禁止業務負載的 control plane |

![NodeNotReady 觸發](img/13-alerts-node-down.png)

`FailedScheduling` 的訊息直接說明了根因：

```text
0/2 nodes are available: 1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: },
1 node(s) had untolerated taint {node.kubernetes.io/unreachable: }
```

![PodPendingTooLong：vLLM 與 cert-manager 同時卡住](img/14b-alert-pending-too-long.png)

**演練挖出 6 個問題，其中 4 個事前沒有預料到**：

| # | 發現 | 改進 |
| --- | --- | --- |
| 1 | 單一 worker、單一副本，沒有備援 | 至少 2 個 worker、vLLM 2 個副本、PodDisruptionBudget |
| 2 | **cert-manager 也只在 worker 上**，一起卡在 Pending | 平台元件一併固定到 infra 節點 |
| 3 | **預設等 300 秒才驅逐** | vLLM 設 `tolerationSeconds: 30` |
| 4 | **告警風暴**：一個根因觸發約 20 個告警 | Alertmanager inhibition：節點掛掉時抑制同節點的 pod 與 target 告警 |
| 5 | **節點重開機後名稱改變**（FQDN → 短名稱），舊節點物件殘留 NotReady，告警無法解除、pod 卡在 Terminating | Ansible 以 `--node-name` 固定名稱；runbook 已加入清除殘留節點的步驟 |
| 6 | 對外 IP 改變，Ansible inventory 失效 | 固定 IP 或動態 inventory |

![告警風暴](img/13b-alert-storm.png)

![重開機後同一台機器變成兩個節點](img/15a-stale-node.png)

**為什麼舊節點不會自動清掉（第 5 項）**

- **沒人刪舊節點物件**：GKE、EKS 等託管 K8s 有 cloud-controller-manager，會向雲端確認 VM 是否還在，不在就自動刪除 Node 物件。自架 k3s 沒有這個元件，K8s 只知道節點沒有回報心跳，分不出是暫時關機還是永久消失，所以只標 NotReady、不刪除。
- **pod 卡在 Terminating 是刻意的安全設計**：pod 要等節點上的 kubelet 確認容器已停止才會真正刪除。舊節點已不存在，沒有人能確認，pod 就一直卡著。K8s 寧可卡住，也不冒險讓同一個 pod 同時跑兩份；這對 StatefulSet 尤其重要，例如 vault-0 若兩份同時寫入，資料會損毀。
- **處理方式**：人工確認舊機器不會回來後 `kubectl delete node`，綁在上面的 pod 隨即清除；根本解法是安裝時以 `--node-name` 固定節點名稱。

完整時間軸與後續行動見 [postmortem](../chaos/postmortems/2026-11-30-node-down-drill.zh-TW.md)。

### 8.5 從演練學到的

- **先確認監控本身不會跟著掛**：這次演練之所以有告警，是因為事前檢查並搬移了監控。
- **演練的價值在於挖出沒想到的依賴**：cert-manager、節點名稱、告警風暴都不在原本的預期裡。
- **修復要選對方法**：拿掉 control plane 的 taint 能讓服務立刻恢復，但會重新引入坑 10。照 runbook 把節點開回來，才是不製造新問題的做法。

---

## 9. 已知限制與後續規劃

### 已知限制

- **只有 CPU 推論**：0.5B 的小模型跑在 4 實體核心上，數字只用來比較設定差異，不代表正式環境的效能。
- **單一 control plane、單一 worker**：`k3s-server` 掉了就無法管理叢集；`k3s-agent-1` 掉了推論服務就完全中斷（節點故障演練實測約 16 分鐘，見 8.4）。
- **control plane 兼任 infra 節點**：為了節省成本，正式環境應獨立出 infra 節點。
- **Vault dev 模式**：資料存在記憶體、root token 固定，只用來展示金鑰流程。
- **雲端 VM 的硬體計數器可能不完整**：perf / uProf 的分析範圍要先用 `bench/perf/check-counters.sh` 確認。
- **Spot 機器隨時可能被收回**：這是刻意的，也是故障演練的素材。

### 後續規劃

- [x] 在 Ansible 對 server 節點加 taint，修正坑 10
- [x] 告警與 SLO 燒耗率規則
- [x] 監控固定到 infra 節點
- [x] OOM 故障演練與 postmortem
- [x] 節點故障演練與 postmortem（關掉唯一的 worker）
- [ ] SLO 燒耗率演練：拉高併發，驗證錯誤預算告警
- [ ] 節點故障演練的後續行動：固定節點名稱、`tolerationSeconds`、Alertmanager inhibition、平台元件移到 infra 節點
- [ ] CPU 綁定實驗：`auto`（只用實體核心）vs `0-7`（含超執行緒）vs `0-3`，比較吞吐量與延遲
- [ ] perf 與 AMD uProf 分析壓測期間的熱點函式
- [ ] 其他故障演練：關掉 server、網路分區、DNS 故障
- [ ] Rolling upgrade 與節點下線：`make upgrade`、`make decommission`
- [ ] 第二階段 GPU 節點（G2 / NVIDIA L4）：GPU operator、DCGM 指標、CPU 對 GPU 壓測比較
- [ ] Grafana 儀表板存成 JSON 放進 repo，重建叢集後自動匯入
