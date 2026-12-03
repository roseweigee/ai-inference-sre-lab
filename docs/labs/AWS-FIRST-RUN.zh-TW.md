# AWS 第一次實跑紀錄（2026-12-03）

> 這份是「實際做過」的紀錄，不是教學範本。每個數字都來自當天的終端機輸出或截圖；沒量到的地方寫「未量測」。
> 截圖都放在 `docs/labs/img/aws/`，已裁掉帳號 ID、帳號名稱、email、電話、瀏覽器網址列。
> 帳號相關的值在文中一律寫成 `<ACCOUNT_ID>`、`<nginx-1 公網 IP>` 這種佔位符。

相關文件：
- 架構與程式碼說明：[AWS-TERRAFORM.zh-TW.md](AWS-TERRAFORM.zh-TW.md)
- CPU pinning 理論：[CPU-PINNING.zh-TW.md](CPU-PINNING.zh-TW.md)
- 成本計算方法：[FINOPS.zh-TW.md](FINOPS.zh-TW.md)
- NGINX 前端：[NGINX-HA.zh-TW.md](NGINX-HA.zh-TW.md)

---

## 0. 一句話總結

從一個全新的 AWS 帳號開始，用 Terraform 建出網路、k3s 叢集和 NGINX 前端，再用 Ansible 把原本跑在 GCP 的整套 stack 原封不動部署上去（Vault、KServe、vLLM、監控）。結果是 vLLM 可以從公網經 NGINX 呼叫。

接著做基準測試時發現 CPU throttling 高達約 90%。追到根因：vLLM 自動綁了 7 條 OpenMP 執行緒，但 CPU limit 只有 6。改成綁 6 條之後，c=8 的吞吐量從 **150.65 → 179.01 tok/s（+19%）**，p95 從 7.048 s 降到 5.967 s。

這次的性質是 **Replatform**（換平台、同一套應用與部署工具），不是資料搬遷。資料搬遷（Velero 備份還原）是下一步。

---

## 1. 時間軸

| 時間（台灣） | 做了什麼 | 結果 |
|---|---|---|
| 上午 | 註冊 AWS 帳號、開 MFA、開 IAM 帳單存取 | 中間遇到 400 錯誤（見 §3.1） |
| 約 11:00 | 建 IAM 使用者 `rhosyn-admin`、設定 AWS CLI | 第一次 AccessDenied（見 §3.2） |
| 約 11:09 | 送出 Spot vCPU 配額提升申請（8 → 16） | `CASE_OPENED` |
| — | `bootstrap`：S3 state bucket + GitHub OIDC plan role | 成功 |
| — | 推上 GitHub，terraform workflow #1 | static 通過；plan 因為 secret 還沒設而跳過 |
| — | `make aws-plan` 第一次 | 2 個錯誤（見 §3.4） |
| — | `make aws-apply` 第一次 | 5 個錯誤，都是新帳號限制（見 §3.5） |
| 11:56 | 拿到 kubeconfig，兩個節點 Ready | k3s v1.30.6 |
| 約 12:06 | `make stack` 完成、vLLM 啟動 | `failed=0` |
| — | 經 NGINX 打 `/v1/completions` | 成功 |
| 12:22–12:31 | 基準測試 c=1/2/4/8（auto 綁核） | c=8：150.65 tok/s |
| 12:27 | 抓 AWS 即時價格 | 見 §6 |
| 12:23–12:31 | Grafana 看到 throttling 約 90% | 開始追根因 |
| 約 12:40 | 改 `VLLM_CPU_OMP_THREADS_BIND=0-5`、滾動更新卡住 | 手動刪舊 pod 解開（見 §3.9） |
| 約 12:45 | 修正後第一次跑 | 165.16 tok/s |
| — | 第二次跑 | **179.01 tok/s** |
| 12:53 | 經 NGINX 跑 160 個請求 | 160 個全錯：self-signed TLS（見 §3.11） |

Grafana 和 vLLM log 是 UTC，所以截圖上的 04:xx 就是台灣的 12:xx。

---

## 2. 最後建出來的環境

```
                     Internet
                        |  HTTPS 443 (self-signed)
             +----------+----------+
             |  nginx-1   nginx-2  |   t4g.small x2 (ARM, On-Demand)
             +----------+----------+   no NLB yet -> clients hit nginx-1
                        |  NodePort
   +--------------------+--------------------+
   | k3s-server   m7a.xlarge   On-Demand     |  control-plane, Vault, monitoring
   | k3s-agent-1  m7a.2xlarge  Spot          |  vLLM (AMD EPYC Genoa, 8 vCPU)
   +-----------------------------------------+
            VPC 10.20.0.0/16, ap-northeast-1
```

新帳號還不能建 NLB（見 §3.5），所以暫時直接打 nginx-1。

| 項目 | 值 |
|---|---|
| Region | ap-northeast-1（東京） |
| k3s | v1.30.6+k3s1，Ubuntu 24.04.5，kernel 7.0.0-1018-aws |
| 模型 | Qwen/Qwen2.5-0.5B-Instruct，vLLM v0.24.0（CPU 後端），max_model_len 2048 |
| vLLM 資源 | requests 4 CPU / limits 6 CPU |
| 對外端點 | `https://<nginx-1 公網 IP>/v1/completions`（`terraform output -raw endpoint`） |
| 每小時成本 | 約 US$0.59（見 §6） |

![兩個節點 Ready](img/aws/01-k3s-nodes-ready.png)

`INTERNAL-IP` 是 10.20.0.x，這是節點之間溝通用的位址（k3s 用 `--node-ip` 指定）。`EXTERNAL-IP` 是 `<none>`，因為 k3s 沒被告知公網 IP。

節點其實放在**公有子網路**、也有公網 IP（ssh 和 kubectl 要用），但 Security Group 只對 `admin_cidrs`（我自己的 IP）開 22 和 6443。為什麼不用私有子網路，見 §2.5。

### 2.1 整條流程：一張圖

這個 lab 用三層工具，每一層只管自己那一段：

| 層 | 工具 | 管什麼 | 狀態存在哪 |
|---|---|---|---|
| 基礎設施 | Terraform | VPC、子網路、SG、EC2、IAM、S3、預算 | S3 上的 tfstate |
| 主機設定 | Ansible | 裝套件、裝 k3s、加入叢集、NGINX 設定 | 沒有狀態，靠冪等（重跑結果一樣） |
| 叢集內 | Helm / kubectl（由 Ansible 呼叫） | 監控、Vault、KServe、vLLM | Kubernetes etcd（k3s 預設 SQLite） |

```
 你的 Mac
   │
   │ ① make aws-plan / aws-apply        (Terraform)
   ▼
 AWS：VPC + 4 台 EC2 + IAM + S3 + Budget
   │
   │ ② make inventory-aws               (Terraform output → hosts.ini)
   ▼
 ansible/inventory/hosts.ini：每台機器的公網 IP（ssh 用）+ 私網 IP（叢集用）
   │
   │ ③ make cluster                     (Ansible site.yml，ssh 進每台機器)
   ▼
 k3s-server + k3s-agent-1 組成叢集
   │
   │ ④ make kubeconfig                  (Ansible 把 k3s.yaml 抓回 Mac)
   ▼
 Mac 上的 kubectl 可以管叢集
   │
   │ ⑤ make stack                       (Ansible → Helm/kubectl)
   ▼
 監控、Loki、Vault、cert-manager、KServe、vLLM 都在跑
   │
   │ ⑥ make vllm-nodeport               (kubectl：開 30080)
   │ ⑦ make nginx                       (Ansible ssh 進 2 台 NGINX)
   ▼
 Internet ──443──▶ NGINX ──30080──▶ vLLM
```

**原則：每一層的輸出，是下一層的輸入。**

- Terraform 建好機器後，把 IP 用 output 交出去。
- Ansible 拿這些 IP 去設定機器，最後產生 kubeconfig。
- kubectl / Helm 拿 kubeconfig 去管叢集。

整條流程中，**沒有任何一個 IP 是手打的**。機器重建、IP 變了，只要從 ② 重跑。

### 2.2 第 ① 步：Terraform 建了什麼

**第 0 步：bootstrap（整個帳號只跑一次）**

`infra/aws/bootstrap` 建 Terraform 自己要用的東西。這是雞生蛋的問題：state 要放在 S3，但 S3 bucket 本身也要有人建，所以 bootstrap 用本機 state 建出 bucket，之後所有環境都用它。

| 資源 | 用途 |
|---|---|
| S3 bucket `ai-inference-sre-lab-tfstate-<ACCOUNT_ID>` | 存 dev/prod 的 tfstate，開 versioning（可以回到上一版 state）和加密 |
| IAM OIDC provider（GitHub） | 讓 GitHub Actions 用短效 token 換 AWS 憑證 |
| IAM role `ai-inference-sre-lab-github-plan` | CI 用，只能讀，只能 `plan` |

**dev 環境：`infra/aws/envs/dev/main.tf` 組合 5 個模組**

```
module.network  --vpc_id, subnet_ids-->  module.ingress (nginx-ha)
module.network  --vpc_id, subnet_ids-->  module.cluster (k3s-cluster)
module.ingress  --security_group_id--->  module.cluster
module.backups  --backup_bucket_arn--->  module.cluster
module.finops   (independent: budget and cost alerts)
```

模組之間靠 output → input 串起來，Terraform 從這些引用推出建立順序：先 network，再 ingress 和 backups，最後 cluster。

| 模組 | 建了什麼 | 重點設計 |
|---|---|---|
| `network` | VPC `10.20.0.0/16`、公有子網路（`cidrsubnet` 切成 /24）、Internet Gateway、路由表、**S3 Gateway Endpoint** | 不建 NAT Gateway（見 §2.5）。S3 endpoint 讓節點到 S3 的流量不出 VPC，而且免費 |
| `k3s-cluster` | 2 台 EC2、server 的 Elastic IP、key pair、SG、IAM role + instance profile | server On-Demand、agent Spot（`persistent`，被收回後會再開）。強制 IMDSv2。IAM 只給 SSM 和備份 bucket 的權限 |
| `nginx-ha` | 2 台 t4g.small（ARM）、SG、（可選）NLB + target group + listener | `create_load_balancer=false` 時不建 NLB，SG 改成允許直連 |
| `backup-bucket` | Velero 用的 S3 bucket（versioning、加密、擋公開存取、dev 保留 30 天） | transition 只保留比保留期限短的 |
| `finops` | 月預算 + email 告警、異常偵測訂閱、（可選）成本分攤標籤 | 新帳號限制都做成開關（§3.5） |

**為什麼 server 要 Elastic IP**：

- kubeconfig 和 k3s 的 TLS 憑證（`--tls-san`）都綁 server 的公網 IP。
- 沒有 EIP 的話，機器 stop/start 後 IP 會變，kubeconfig 就連不上，憑證也對不上。
- agent 不需要，因為 agent 是用**私網 IP** 連 server 的。

**Security Group 規則（叢集節點）**：

| 規則 | 來源 | 埠 | 為什麼 |
|---|---|---|---|
| `admin_ssh` | `admin_cidrs` | 22 | Ansible 要 ssh |
| `admin_api` | `admin_cidrs` | 6443 | Mac 上的 kubectl |
| `intra_cluster` | 同一個 SG | 全部 | 節點之間：flannel VXLAN、kubelet 10250、etcd 等 |
| `from_ingress` | NGINX 的 SG | 30080 | 只有 NGINX 能打 NodePort，網際網路打不到 |
| egress | 0.0.0.0/0 | 全部 | 拉映像、裝套件、下載模型 |

`from_ingress` 的來源是**另一個 SG**，不是 IP。NGINX 換機器、換 IP 都不用改規則，這是 AWS 上「用身分而不是用位址」做存取控制的寫法。

### 2.3 第 ② 步：Terraform → Ansible 的交接

```bash
make inventory-aws        # = ./infra/aws/render-inventory.sh dev
```

- Terraform 的 `ansible_inventory` output 用 `templatefile()` 套 `infra/aws/templates/hosts.ini.tftpl`，直接吐出完整的 Ansible inventory。
- 每台機器有兩個 IP：
  - `ansible_host` = 公網 IP，Mac 用它 ssh 進去。
  - `private_ip` = 私網 IP，叢集內部互連、NGINX upstream 都用它。

產出長這樣（IP 用佔位符）：

```ini
[server]
k3s-server ansible_host=<公網> private_ip=10.20.0.x
[agents]
k3s-agent-1 ansible_host=<公網> private_ip=10.20.0.110
[nginx]
nginx-1 ansible_host=<公網> private_ip=10.20.0.x
nginx-2 ansible_host=<公網> private_ip=10.20.0.x
```

- **為什麼不手寫 inventory**：Spot 機器被收回再開時，公網 IP 會變。手寫一定會忘記改。由 Terraform 產生，state 就是唯一的真相來源。
- **每次 `apply` 之後都要重跑 ②**。
- 共用變數在 `ansible/inventory/group_vars/all.yml`：k3s 版本 `v1.30.6+k3s1`；server 的私網和公網 IP 由 `hostvars` 從 inventory 推出來，不寫死。

### 2.4 第 ③–⑦ 步：Ansible 跑了什麼

**③ `make cluster` → `ansible/playbooks/site.yml`**

一個 playbook 裡有 4 個 play，依序執行：

| Play | 跑在哪 | 做什麼 | 為什麼 |
|---|---|---|---|
| Common node prep | 所有 k3s 節點 | 裝 curl、numactl、linux-tools、jq；`swapoff -a`；記錄 `lscpu` | kubelet 要求關 swap；CPU 型號是效能報告的證據 |
| Install k3s server | k3s-server | 官方腳本裝指定版本的 k3s server | 見下面的參數說明 |
| Join agents | k3s-agent-1 | 用 server 的私網 IP 和 token 加入叢集 | token 從 server 讀出來，用 `hostvars` 傳給 agent，不落地 |
| Verify + taint | k3s-server | 等所有節點 Ready；給 server 打 `NoSchedule` taint | 讓工作負載只跑在 agent 上 |

server 的安裝參數：

| 參數 | 為什麼 |
|---|---|
| `INSTALL_K3S_VERSION=v1.30.6+k3s1` | 釘版本，重建結果才一致；升版用 `make upgrade` |
| `--tls-san <公網 IP>` | API server 憑證要包含公網 IP，Mac 才能用 TLS 連 |
| `--node-ip <私網 IP>` | 叢集內部用私網通訊，不繞公網 |
| `--node-name k3s-server` | 節點名用 inventory 名稱，不用 AWS 的 `ip-10-20-0-x`。重建機器時才不會冒出一個新節點、舊的永遠 NotReady |
| `--disable traefik` | 不用 k3s 內建的 ingress，入口統一由外部 NGINX 處理 |
| `--write-kubeconfig-mode 644` | 讓 ④ 能讀 kubeconfig |

**冪等**：安裝 task 有 `creates: /usr/local/bin/k3s`，已經裝過就跳過。所以 `make cluster` 可以放心重跑。

**副作用（下午踩到的）**：因為 server 有 taint，KServe controller 和 cert-manager 也都跑在 agent 上。drain agent 時它們一起被趕走，webhook 就暫時不能用（見 §5.3）。

**④ `make kubeconfig` → `fetch-kubeconfig.yml`**

1. 從 server 抓 `/etc/rancher/k3s/k3s.yaml` 到 repo 根目錄的 `kubeconfig`（已在 `.gitignore`）。
2. 把裡面的 `https://127.0.0.1:6443` 換成 `https://<server 公網 IP>:6443`。

Makefile 會 `export KUBECONFIG=$(CURDIR)/kubeconfig`，所以用 make 跑的指令都會打到對的叢集。但**自己開的終端機視窗要手動 export**（§3.6）。

**⑤ `make stack` → `deploy-stack.yml`**

依賴關係決定順序：

| 順序 | 元件 | 命名空間 | 為什麼在這個位置 |
|---|---|---|---|
| 1 | Helm repos | — | 後面的 chart 都從這裡來 |
| 2 | kube-prometheus-stack（Prometheus、Grafana、Alertmanager） | monitoring | 先有監控，後面的元件一起來就有指標 |
| 3 | Loki + Promtail | monitoring | 集中 log |
| 4 | Vault（**dev mode**） | vault | 放 API key。dev mode 資料在記憶體、重啟就沒了，只適合 lab |
| 5 | cert-manager | cert-manager | KServe 的 webhook 需要 TLS 憑證，由它簽 |
| 6 | KServe CRDs | kserve | 先讓 API server 認得 `InferenceService` 這個型別 |
| 7 | KServe controller（**RawDeployment** 模式） | kserve | 不裝 Knative/Istio，直接產生 Deployment + Service，CPU lab 最輕量 |
| 8 | 命名空間 `llm` | — | |
| 9 | `vault-secret.yml`（import） | llm | port-forward 到 Vault → 沒有 key 就產生一把隨機 key 寫進 KV v2 → 讀回 → 建成 K8s Secret `vllm-api-key` |
| 10 | vLLM InferenceService + PodMonitor | llm | isvc 引用 secret 當 API key；PodMonitor 讓 Prometheus 抓 vLLM 的 `/metrics` |
| 11 | 等 isvc Ready（最多 900 s） | — | 第一次要拉映像、下載模型，很慢 |

**為什麼 5 一定在 7 前面**：KServe 的 admission webhook 需要 cert-manager 簽的憑證。沒有 cert-manager，KServe controller 起不來，webhook 也不會通。

**⑥ `make vllm-nodeport`**

- KServe 建的 Service 是 ClusterIP，叢集外連不到。
- `k8s/kserve/vllm-nodeport.yaml` 另外開一個 NodePort Service（30080 → vLLM），選中同一組 pod。
- NodePort 在**每個節點**上都會開，所以 NGINX 打任何一個節點的 30080 都能到 vLLM。

**⑦ `make nginx` → `nginx.yml`**（跑在 nginx-1、nginx-2）

1. 裝 nginx、openssl。
2. 憑證不存在才產生 self-signed（30 天）。冪等，重跑不會換憑證。
3. 用 `nginx-vllm.conf.j2` 產生站台設定：
   - `upstream vllm` 列出**每個 k3s 節點的私網 IP:30080**，從 inventory 的 `hostvars` 迴圈產生。
   - `max_fails=3 fail_timeout=10s`：連續失敗 3 次就暫時踢掉那個節點。
   - `proxy_next_upstream error timeout http_502 http_503` + `tries 2`：一個節點失敗就自動換下一個。
   - 每個 client IP 限 10 req/s、burst 20：保護 CPU 推論不被單一呼叫者拖垮。
   - 80 轉 443；`listen 443 ssl http2`（Ubuntu 24.04 的 nginx 1.24 還不支援 `http2 on;`）。
4. 刪掉預設站台。
5. **`nginx -t` 驗證通過才 reload**。設定寫錯也不會把正在跑的 NGINX 弄掛。

### 2.5 一個請求怎麼走

```
curl https://<nginx-1 公網 IP>/v1/completions
  │ ① SG：只允許 admin_cidrs 連 443（dev 只有我能打）
  ▼
nginx-1:443  TLS 終結、限流、記 log（含 upstream 位址與耗時）
  │ ② proxy_pass http://vllm → 10.20.0.x:30080（私網）
  │    SG：節點的 30080 只收來自 NGINX SG 的流量
  ▼
任一節點:30080  kube-proxy（iptables）NodePort 規則
  │ ③ 轉到 vLLM pod 的 IP:8080（flannel VXLAN，跨節點也能到）
  ▼
vLLM pod（k3s-agent-1）  檢查 Bearer token（來自 Vault 同步的 Secret）→ 推論 → 回傳
```

**為什麼用公有子網路，而不是私有子網路加 NAT**：

- 私有子網路的節點要上網（拉映像、下載模型）就要 NAT Gateway。NAT 每小時固定收費，經過它的每 GB 流量還要另收處理費；這個 lab 每次重建都要重新下載映像和模型，這筆費用跑不掉。
- 這是 lab，所以選擇：公有子網路加嚴格的 SG（22 和 6443 只開給我的 IP，30080 只開給 NGINX）。
- **正式環境**會改成私有子網路，用 NAT 或 VPC endpoint 出網，ssh 改用 SSM Session Manager（IAM role 已經掛了 SSM 權限，就是為此預留的）。

### 2.6 一頁指令（從零到可以打 API）

```bash
# 0. 只做一次
terraform -chdir=infra/aws/bootstrap init && terraform -chdir=infra/aws/bootstrap apply
cp infra/aws/envs/dev/backend.hcl.example infra/aws/envs/dev/backend.hcl          # 填 state bucket
cp infra/aws/envs/dev/terraform.tfvars.example infra/aws/envs/dev/terraform.tfvars  # 填 IP、公鑰、email

# 1. 基礎設施
make aws-plan          # init + plan -out=tfplan（先看清楚要建什麼）
make aws-apply         # 只套用剛剛看過的那份 plan

# 2. 交接
make inventory-aws

# 3–4. 叢集
make cluster
make kubeconfig && export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide

# 5. 平台與模型
make stack             # 最久的是等 vLLM 拉映像、下載模型
kubectl -n llm get isvc

# 6–7. 對外
make vllm-nodeport
make nginx
curl -sk "$(terraform -chdir=infra/aws/envs/dev output -raw endpoint)" \
  -H "Authorization: Bearer $VLLM_API_KEY" -H "Content-Type: application/json" \
  -d '{"model":"Qwen/Qwen2.5-0.5B-Instruct","prompt":"Hello","max_tokens":20}'

# 收尾
make aws-destroy
```

`plan -out` 加 `apply tfplan` 分兩步：apply 的一定是你看過的那份計畫。如果中間有人改了 state 或 code，apply 會拒絕，不會偷偷做別的事。

---

## 3. 每一步與踩到的坑

每個坑都照同一個格式寫：**現象 → 根因 → 修法 → 學到什麼**。

### 3.1 註冊帳號：落到新版「projects」流程、MFA 之後 400

- **現象**：註冊頁把我帶到新的 Builder ID / projects 體驗，不是傳統的 root 帳號。設好 MFA 後出現 HTTP 400。
- **根因**：新流程和傳統 console 登入是兩條不同的路，MFA 完成後的 redirect 沒有接回 console。
- **修法**：改走傳統（進階）註冊，再直接開 `https://console.aws.amazon.com/` 登入。
- **學到**：root 帳號只用來開 IAM 使用者和帳單權限，日常操作都用 IAM 使用者。

### 3.2 IAM：AdministratorAccess 放成了「許可範圍」

- **現象**：`aws sts get-caller-identity` 成功，但後面的指令全部 `AccessDenied`。
- **根因**：建使用者時把 AdministratorAccess 設成 **permissions boundary（許可範圍）**，沒有掛成 **permission policy（許可政策）**。

![錯誤：AdministratorAccess 只是許可範圍](img/aws/06-iam-boundary-mistake.png)

- **原理**：AWS 的有效權限是兩者的**交集**。
  - 許可政策決定「給你什麼」。
  - 許可範圍決定「最多能給到哪裡」。
  - 只有範圍、沒有政策，交集就是「幾乎什麼都沒有」（只剩 IAMUserChangePassword）。
  - 許可範圍是給「委派別人建使用者」時用的護欄，不是拿來給權限的。
- **修法**：直接掛上 AdministratorAccess 政策，並移除許可範圍。

![修正後：直接掛政策，許可範圍未設定](img/aws/07-iam-policy-fixed.png)

- 另外要用 root 開「IAM 使用者和角色存取帳單資訊」，IAM 使用者才看得到 Billing 和 Budgets：

![IAM 帳單存取已啟用](img/aws/08-iam-billing-access.png)

### 3.3 Bootstrap 與 GitHub Actions

`infra/aws/bootstrap` 只跑一次，建兩樣東西：

1. **S3 state bucket**（`ai-inference-sre-lab-tfstate-<ACCOUNT_ID>`）
   - 開 versioning 與加密，靠 `use_lockfile` 做鎖。
   - Terraform 1.10 以後不需要 DynamoDB 也能鎖。
2. **GitHub OIDC plan role**（`ai-inference-sre-lab-github-plan`）
   - GitHub Actions 用 OIDC token 換短效憑證，repo 裡不需要放任何 access key。
   - 這個 role 只有唯讀加讀 state 的權限，所以 CI 只能 `plan`，不能 `apply`。

坑：

- `backend.hcl` 和 `terraform.tfvars` 一開始建在 `bootstrap/` 底下。它們應該在 `envs/dev/`，因為 bootstrap 自己的 state 是本機的，dev 才用遠端 state。
- tfvars 裡的 email 佔位符忘了改。

第一次 workflow：static job（fmt / validate / tflint）通過。plan job 因為 `AWS_PLAN_ROLE_ARN` secret 還沒設，所以**刻意跳過**，不是失敗。設計上沒有 secret 時要能安全跳過，fork 的 PR 也不會壞。

![terraform workflow #1](img/aws/04-gha-terraform-run1.png)

還有 3 個 Node.js 20 deprecation 警告，是 `actions/checkout@v4` 這類 action 的版本問題，不影響結果，之後升版即可：

![Node 20 警告](img/aws/05-gha-node20-warnings.png)

### 3.4 `make aws-plan` 的兩個錯誤（commit 2abcffb）

**錯誤 1：`count` 依賴一個 apply 之後才知道的值**

- **現象**：`Invalid count argument ... depends on resource attributes that cannot be determined until apply`。
- **根因**：寫了 `count = var.ingress_sg_id != null ? 1 : 0`。那個 SG id 在 plan 時是 `(known after apply)`。
- **原理**：
  - `count` / `for_each` 決定「要建幾個資源」，plan 階段就必須知道。
  - 資源的 id 要等 AWS 真的建出來才有。
  - 所以「建幾個」不能依賴「別的資源的 id」。
- **修法**：改成一個 plan 時就確定的布林 `allow_nodeports_from_ingress = true`，id 只放在資源本體裡用。

**錯誤 2：名稱超過 32 字元**

- **根因**：ELB 和 target group 的名稱上限是 32 字元。`ai-inference-sre-lab-dev-tg-30080` 超過了。
- **修法**：加 `short_name = "aisre-dev"`，名稱改成 `aisre-dev-nlb`、`aisre-dev-tg-30080`。

### 3.5 `make aws-apply` 的五個錯誤：新帳號限制（commit 8c8085c）

這些在已經用了一段時間的帳號上都不會出現，**只有全新帳號才會撞到**。

| # | 錯誤 | 根因 | 修法 |
|---|---|---|---|
| 1 | S3 lifecycle：expiration 天數不合法 | dev 備份保留 30 天，但規則裡也有「30 天轉 IA」。AWS 要求 expiration 必須**晚於**所有 transition，同一天也不行 | transition 改成 dynamic block，只保留 `days < retention_days` 的 |
| 2–4 | Cost allocation tag key 找不到（×3） | tag 要先出現在**帳單**上（約 24 小時）才能啟用成成本分攤標籤 | 加 `activate_cost_allocation_tags`，預設 false，隔天再開 |
| 5 | Anomaly monitor 超過上限 | 每個帳號只能有一個 SERVICE 類型的 monitor，AWS 已經自動建了一個 | 加 `create_anomaly_monitor = false`，用 `anomaly_monitor_arn` 訂閱既有的那個 |
| 6 | `This AWS account currently does not support creating load balancers` | 新帳號要開 Support case 才能建 ELB | 加 `create_load_balancer`，暫時 false：不建 NLB，SG 開放直連 NGINX，`endpoint` output 用 `coalesce()` 退回 nginx-1 的 IP |

第 6 個是「第 5 種」錯誤，因為 tag 那個錯誤出現了 3 次，所以總共 6 行。

**學到**：

- 把「帳號層級的前提」做成變數開關，而不是寫死。同一份 code 在新帳號和舊帳號都要能跑。
- 這也是為什麼 dev 和 prod 要分開 `envs/`：開關的值不一樣，模組是同一份。

### 3.6 叢集連線

- 本機的 `KUBECONFIG` 還指著 GCP 的叢集，所以 `kubectl` timeout。
- 修法：`make kubeconfig` 會從 server 抓 `/etc/rancher/k3s/k3s.yaml`，把 server 位址換成可連的 IP。接著 `export KUBECONFIG=$PWD/kubeconfig`。
- **教訓**：每開一個新的終端機視窗，都要重新 `export KUBECONFIG=...` 和 `source .venv/bin/activate`，不然會打到錯的叢集，或找不到套件。
  - 建議做一個 `env.sh`，每個新視窗先 `source env.sh`。
  - venv 一開始建在家目錄，後來改建在 repo 裡。

### 3.7 Vault port-forward 卡住：11 月 19 日的殭屍程序

- **現象**：`make stack` 在 vault-secret 這步 timeout。
- **追查**：
  - `lsof -i :8200` 發現 8200 埠已被佔用。
  - `ps` 看到一個 **11 月 19 日**（之前做 GCP lab 時）留下的 `kubectl port-forward`，還在背景跑。
- **根因**：新的 port-forward 綁不到 8200，Ansible 連到的是舊的、指向已經不存在的 GCP 叢集的那條。
- **修法**：`kill` 掉舊程序，重跑 `make stack`，PLAY RECAP `failed=0`。
- **學到**：背景 port-forward 不會自己死。腳本裡用到 port-forward 時，要記錄 PID 並在結束時 `trap` 清掉。

### 3.8 第一次打通

```bash
# 叢集內（經 port-forward 18080）
curl -s http://127.0.0.1:18080/v1/models -H "Authorization: Bearer $VLLM_API_KEY"
```

![/v1/models](img/aws/02-vllm-models.png)

```bash
# 公網 → NGINX（443, self-signed 所以 -k）→ NodePort → vLLM
ENDPOINT=$(terraform -chdir=infra/aws/envs/dev output -raw endpoint)
curl -sk "$ENDPOINT" -H "Authorization: Bearer $VLLM_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"Qwen/Qwen2.5-0.5B-Instruct","prompt":"Hello from AWS, ","max_tokens":20}'
```

![經 NGINX 的 completion](img/aws/03-completion-via-nginx.png)

`system_fingerprint: vllm-0.24.0`，`completion_tokens: 20`。整條路徑通了：Internet → NGINX → NodePort → KServe predictor → vLLM。

### 3.9 改綁核時的滾動更新死結

- **現象**：改了 isvc 的環境變數之後，新 pod 一直 `Pending`，事件是 `Insufficient cpu`。
- **根因**：
  - Deployment 預設 `maxUnavailable: 25%`、`maxSurge: 25%`。只有 1 個副本時，25% 往下取整是 0、往上取整是 1，所以變成「新的先起來，舊的才砍」。
  - 但 agent 只有 8 vCPU，舊 pod 已經 request 4。新 pod 也要 4，加上 DaemonSet 和系統保留就不夠了。
  - 新的等舊的讓位，舊的等新的 Ready，形成死結。
- **修法**：手動刪掉舊 pod。舊 ReplicaSet 又補了一個 pod，那個也 Pending，等 rollout 完成後被清掉。
- **自動化**：`bench/lib.sh` 的 `wait_rollout` 會偵測「新 pod 連續 3 次 Pending」，然後自動刪掉舊 hash 的 pod。
- **正式環境的做法**：
  - 單節點或剩餘容量不足時，rolling update 的 surge 策略會死結。
  - 正式環境的解法是留 headroom（N+1 容量），或對這類工作負載改用 `Recreate` 策略，接受短暫中斷。

### 3.10 看 Grafana 要注意的兩件事

1. **儀表板是用 pod 名稱篩選的**。pod 重建後名稱會變（例如 `...-78449c779f-5mzq6` 變成 `...-57bc6784b6-hz78l`），要在上方的 pod 下拉選單切到新的 pod，才看得到新資料。
2. **rate 視窗會把短的壓測抹平**。一輪 c=8、40 個請求只跑三十幾秒，`rate(...[5m])` 會把它跟前後的閒置時間平均在一起，所以圖上的峰值會比實際低。
   - 圖適合看趨勢、做前後對比（§4.4）。要精確的數字，改用 **cgroup `cpu.stat` 的前後差值**。

### 3.11 從筆電打 NGINX：160 個請求全錯

![160 errors](img/aws/19-nginx-bench-errors.png)

- **根因（主因）**：NGINX 用 self-signed 憑證，`httpx` 預設驗證憑證，所以每個請求都 TLS 失敗。
- 上面那幾行 `portforward.go ... Timeout occurred` 是另一個背景 port-forward 在吵，跟這次的錯誤無關，但也說明了**從手機熱點跑 port-forward 不穩**。
- **修法**：
  - `loadtest.py` 加 `--insecure`。只給 lab 的 self-signed 用，正式環境要換 ACM 或 Let's Encrypt 憑證。
  - 叢集內的壓測改成在 k3s-server 上跑一個 Kubernetes Job（`bench/lib.sh` 的 `run_load`），不再經過筆電的 port-forward。網路抖動不會再污染延遲數字。

---

## 4. 基準測試

設定：`bench/loadtest.py`，每個並發等級 40 個請求，`max_tokens` 依腳本預設，經 port-forward 打 `vllm-cpu-predictor`。

### 4.1 第一輪：預設（auto 綁核）

![auto binding c=1..8](img/aws/10-bench-auto-binding.png)

| 並發 | ok | tok/s | p50 (s) | p95 (s) | req/s |
|---|---|---|---|---|---|
| 1 | 40 | 21.33 | 5.914 | 6.725 | 0.167 |
| 2 | 40 | 41.66 | 6.134 | 6.825 | 0.325 |
| 4 | 40 | 80.96 | 6.199 | 6.634 | 0.633 |
| 8 | 40 | 150.65 | 6.754 | 7.048 | 1.177 |

- 吞吐量幾乎隨並發線性成長，這是 continuous batching 的效果。
- 但 c=8 的 p50 從 5.9 s 漲到 6.75 s，表示有東西在拖。

vLLM 自己的 log 也對得上：單一請求時生成速度約 22 tok/s。

![vLLM engine log](img/aws/11-vllm-engine-logs.png)

### 4.2 發現 throttling

壓測期間 Grafana 的 CPU Throttling 面板：

![throttling 約 90%](img/aws/12-grafana-throttling-before.png)

- CPU Usage 爬到接近 6（剛好是 limit），**throttling 維持在 90% 以上**。
- 這裡的 throttling = `nr_throttled / nr_periods`。在 CFS 的每個 100 ms 週期裡，有 9 成的週期 container 把配額用完、被暫停到下個週期。

### 4.3 追根因

**第一步：看 cgroup 原始計數**

![cpu.stat 與 OMP 設定](img/aws/13-cpustat-and-omp-auto.png)

- `nr_periods 15942`、`nr_throttled 4281`，從 pod 啟動累計到當時。
  - 這包含大量閒置時間，所以平均只有 27%，壓測期間才是 90%。
- log 裡 `VLLM_CPU_OMP_THREADS_BIND='auto'`。

**第二步：看 vLLM 實際綁了哪些核**

![core ids 0-6](img/aws/14-omp-core-ids.png)

```
local_rank=0, core ids=[0, 1, 2, 3, 4, 5, 6]
reserved_cpus=[7]
```

**根因**：

- vLLM 的 auto 模式看的是**節點**上的 CPU（8 顆），保留 1 顆給自己的 API server，剩下 7 顆跑 OpenMP。
- 但 container 的 CPU limit 是 **6**。
- CFS quota 限的是「CPU 時間」，不是「哪幾顆核」：
  - 7 條執行緒同時忙，每 100 ms 會用掉 700 ms 的 CPU 時間。
  - 配額只有 600 ms，所以每個週期都在約 86 ms 時被全部暫停，等下個週期。
- OpenMP 的平行迴圈要等**最慢的那條執行緒**到達 barrier。任何一條被暫停，其他 6 條都得空等。

這就是「limit 和執行緒數對不上」的經典問題。GCP 那邊沒出現，因為 GCP 的 CPU 一直穩在 4.00 核，配置不同。

**第三步：修正**

```bash
kubectl -n llm patch isvc vllm-cpu --type=json -p='[
  {"op":"replace","path":"/spec/predictor/model/env/3/value","value":"0-5"}]'
```

`VLLM_CPU_OMP_THREADS_BIND=0-5` 讓 OpenMP 只用 6 條執行緒，跟 limit 一致。

### 4.4 修正後

| 測試 | 並發 | tok/s | p50 (s) | p95 (s) | 跟 auto 比 |
|---|---|---|---|---|---|
| auto（修正前） | 8 | 150.65 | 6.754 | 7.048 | — |
| bind 0-5，重啟後第一次 | 8 | 165.16 | 5.854 | 7.398 | +9.6% |
| bind 0-5，第二次 | 8 | **179.01** | **5.690** | **5.967** | **+18.8%** |

![bind 0-5 第一次](img/aws/15-bench-bind-0-5.png)
![bind 0-5 第二次](img/aws/18-bench-bind-0-5-rerun.png)

**Grafana 前後對比**（同一個面板、同樣的 15 分鐘視窗）：

![Grafana 修正前後對比](img/aws/20-grafana-before-after.png)

| | 修正前（auto，7 條執行緒） | 修正後（bind 0-5，6 條執行緒） |
|---|---|---|
| CPU Throttling | 壓測期間整段 **90% 以上** | 峰值約 **25%** |
| CPU Usage | 爬到貼著 limit 6 | 約 0.9 |
| 壓測長度 | c=1→2→4→8 連跑約 10 分鐘 | 兩輪 c=8，每輪約半分鐘 |

讀圖要注意：

- **Throttling 是比例**（被暫停的週期 ÷ 總週期），壓測長短對它影響比較小，所以這一列可以直接比：從 90% 以上降到 25% 左右。
- **CPU Usage 不能直接比**：修正後的壓測很短，被 5 分鐘的 rate 視窗跟閒置時間平均掉了，0.9 不代表 vLLM 只用了 0.9 核（§3.10）。
- 修正後的精確值用 `cpu.stat` 差值算是 31.6%，而且這個視窗包含閒置時間（下面會說明）。

修正前，CPU 用量一直貼著 limit，九成的 CFS 週期都被暫停。修正後執行緒數等於 limit，大部分週期內做得完，不再被卡住。

**為什麼第一次比較慢**：重啟後的暖機效應。

- PyTorch inductor 會對還沒編譯過的形狀做編譯，prefix cache 是空的，記憶體配置也還沒穩定。
- 第一次 p95 7.398 s 甚至比修正前還高，就是被前幾個冷請求拉高的。
- 所以 `bench/lib.sh` 現在每次量測前都先跑 16 個請求暖機，結果丟掉不算。

**修正後還有沒有 throttling**：有，但少很多。

- 用 `cpu.stat` 前後差值：(1309 − 560) / (7051 − 4679) = 749 / 2372 = **31.6%**。
- 這個視窗包含閒置時間，而且 API server 程序（tokenize、HTTP）也在同一個 container 裡和 6 條 OMP 執行緒搶那 6 核配額。
- 下一步可以試 `0-4`（留 1 核給 API server）或把 limit 提到 7。

### 4.5 跟 GCP 比

| 環境 | 機型 | c=8 tok/s | p50 (s) |
|---|---|---|---|
| GCP（之前） | C3D（AMD Genoa） | 180.52 | 5.653 |
| AWS（修正後） | m7a.2xlarge（AMD Genoa） | 179.01 | 5.690 |

修正之後兩邊幾乎一樣（差 0.8%）。**同一套 manifest 換雲端，效能可以重現**，前提是 CPU 設定要和節點對齊。

---

## 5. 下午：AMD 實驗（CPU Manager 與 CCX）

上午的修正是在「應用層」把執行緒數和 limit 對齊。下午要驗證「kubelet 層」的做法：

- **CPU Manager static policy**：
  - Guaranteed QoS（requests = limits，且是整數）的 pod 會拿到**獨佔的核**，用 cpuset 綁死，不和別人共用。
  - 理論上鄰居再吵也不會影響它。
- **CCX（Core Complex）**：
  - AMD EPYC 把核分成好幾組，每組共用一塊 L3 cache。
  - 執行緒放在同一個 CCX 裡，L3 命中率比較高；跨 CCX 要經過 Infinity Fabric，延遲比較高。

| 案例 | CPU Manager | QoS | 綁核 | 鄰居 |
|---|---|---|---|---|
| A | none | Burstable 4/6 | 0-5 | 安靜 |
| B | none | Burstable 4/6 | 0-5 | 吵（stress-ng） |
| C | static | Guaranteed 6/6 | auto | 吵 |
| D | static | Guaranteed 6/6 | auto | 安靜 |

**預期**：B 比 A 慢很多（共享核被搶），C 和 D 差不多（獨佔核不受影響）。

```bash
make cpu-topology                 # 先看 L3 分組，存到 bench/results/topology-<日期>.txt
./bench/experiments-cpumanager.sh # A→D 約 45–60 分鐘
make experiments-ccx              # 同 CCX vs 跨 CCX；只有一組 L3 時會直接說明並結束
```

狀態：腳本已完成，實驗進行中，結果會補在這一節（只放實際量到的數字）。

### 5.1 拓撲：m7a.2xlarge 只有一個 CCX（14:36 實測）

```
Model name:          AMD EPYC 9R14          ← AWS 客製的 Genoa
Thread(s) per core:  1                      ← m7a 不開 SMT，1 vCPU = 1 實體核
Core(s) per socket:  8
L3 cache:            32 MiB (1 instance)
CPUs sharing an L3:  0-7
```

- Genoa 的一個 CCX 就是 8 核共用 32 MiB L3。這台的 8 個 vCPU 剛好全在同一個 CCX 裡。
- 所以在這個機型上，「同 CCX vs 跨 CCX」**沒有東西可以比**，`experiments-ccx.sh` 偵測到只有一組 L3，就直接結束了。
- 要做這個比較，至少要 m7a.4xlarge（16 vCPU）。但目前 Spot 配額是 8 vCPU（提升到 16 的申請還在處理），所以先跳過。

### 5.2 CPU Manager 第一次跑：agent 沒有 `/etc/rancher/k3s`

- **現象**：playbook 在寫 `/etc/rancher/k3s/config.yaml` 時失敗：`Destination directory /etc/rancher/k3s does not exist`。
- **根因**：k3s 安裝腳本只在 server 上建這個目錄（放 `k3s.yaml`）。agent 是用環境變數加入叢集的，不會建這個目錄。
- **更大的問題**：失敗點在 drain **之後**，所以節點停在 cordoned 狀態，vLLM 被趕走後一直 Pending。
- **修法**：
  - 先建目錄。
  - drain 之後的步驟全部包進 `block`，用 `always` 保證一定會啟動 agent 並 uncordon。
  - 這是維運腳本的基本原則：**改變狀態的步驟失敗時，也要把系統還原到可服務的狀態**。

### 5.3 切完 policy 馬上改 isvc：webhook 沒有 endpoint

- **現象**：playbook 成功了（`failed=0`），但接下來的 `kubectl patch isvc` 失敗：`failed calling webhook "inferenceservice.kserve-webhook-server.defaulter" ... no endpoints available`。
- **根因**：
  - server 有 NoSchedule taint（§2.4），所以 KServe controller 跑在 agent 上。
  - drain agent 時它也被趕走，uncordon 之後要重新排程、啟動。
  - 在它 Ready 之前，webhook Service 背後沒有 pod。API server 叫不到 webhook，就直接拒絕寫入。
- **修法**：`bench/lib.sh` 加 `wait_platform`。切完 policy 後先等 cert-manager 和 kserve 的 Deployment 都 Available，再確認 webhook Service 真的有 endpoint，才繼續。
- **學到**：drain 一個節點影響的不只是應用，還有跑在上面的控制器和 webhook。那段時間叢集會「讀得到、寫不進去」。正式環境的做法是讓控制面元件跑多副本加 PodDisruptionBudget，或固定放在不會被 drain 的節點上。

---

## 6. 成本

### 6.1 即時價格

![fetch-prices](img/aws/09-fetch-prices.png)

ap-northeast-1，2026-12-03T04:27Z，USD/小時：

| 機型 | On-Demand | Spot | Spot 折扣 |
|---|---|---|---|
| m7a.xlarge | 0.29946 | 0.1057 | 65% |
| m7a.2xlarge | 0.59892 | 0.2447 | 59% |
| c7a.2xlarge | 0.5168 | 0.2005 | 61% |
| t4g.small | 0.0216 | 0.0075 | 65% |
| g6.xlarge（GPU，參考） | 1.1672 | 0.5915 | 49% |

### 6.2 每百萬 token 成本

dev 的實際配置：server On-Demand、agent Spot、NGINX ×2 On-Demand。

```
每小時 = 0.29946 + 0.2447 + 2 × 0.0216 = 0.5874 USD
每小時 token = 179.01 × 3600 = 644,436
每 1M token = 0.5874 / 0.644436 ≈ US$0.91
```

| 情境 | 每小時 | 每 1M token |
|---|---|---|
| 現在的配置（agent Spot） | US$0.587 | 約 US$0.91 |
| 全部 On-Demand | US$0.942 | 約 US$1.46 |

**這個數字的前提與漏算**：

- 假設 **100% 使用率**。實際上沒流量時也在付錢，使用率 30% 時成本約變 3 倍。
- 沒算 public IPv4（每個 US$0.005/h）、EBS、跨 AZ 流量、CloudWatch。
- `cost_per_token.py --spot-scope agents` 就是照這個配置算的；`--spot-scope all` 是假設全部都用 Spot。

### 6.3 為什麼一定要 destroy

- 這套放一個月：0.5874 × 730 ≈ **US$430**，預算只有 US$30。
- **用完一定要 `make aws-destroy`**。Budget 告警只會通知，不會自動關機。

---

## 7. 安全上做對的事

- Access key 從來沒有貼進聊天或 Git。CLI 憑證放在 `~/.aws/credentials`。
- GitHub Actions 用 OIDC 換短效憑證，repo 裡沒有長期金鑰，而且 role 只能 plan。
- `terraform.tfvars`、`backend.hcl`、`kubeconfig`、SSH 私鑰都在 `.gitignore`。
- 實例開 IMDSv2（防 SSRF 偷 metadata 憑證），SSH 只開給 `admin_cidrs`。
- 截圖放進 repo 前裁掉了帳號 ID、帳號名稱、email、電話、網址列；含個資的 MFA 頁和帳號設定頁沒有放。

---

## 8. 學到的

1. **「limit 和執行緒數要對齊」**
   - CFS quota 限的是 CPU 時間，不是核數。執行緒比 limit 多，就會每個週期都被 throttle。
   - 平行運算要等最慢的那條，所以損失被放大。
   - 實測修正後 +19% 吞吐、p95 −15%。
   - 偵測方法：`cpu.stat` 的 `nr_throttled/nr_periods`，加上應用自己印出的綁核資訊。
2. **新帳號限制要做成開關**：ELB、cost allocation tag、anomaly monitor、配額都是帳號狀態，不是 code 的錯。用變數控制，同一份模組才能在所有帳號跑。
3. **Terraform 的 plan-time vs apply-time**：`count`/`for_each` 不能依賴 apply 後才知道的值。
4. **IAM 許可範圍 ≠ 許可政策**：有效權限是交集。
5. **量測紀律**：
   - 暖機要丟掉。
   - 短測不要信 Grafana 的 rate，用計數器差值。
   - 壓測工具放在叢集內，排除網路抖動。
   - 同一條件跑兩次以上。
6. **容量不足時 rolling update 會死結**：留 headroom 或用 Recreate。
7. **這是 Replatform 不是 Migration**：應用和部署工具不變，只換底層平台。真正的遷移還要搬狀態（Vault 資料、PV），下一步用 Velero 做。

一分鐘摘要（STAR）：

> **S**：把一套原本跑在 GCP 的 LLM 推論 lab 用 Terraform 搬到 AWS，基準測試發現吞吐量比 GCP 低約 17%。
> **T**：找出原因並修正，要能用數據證明。
> **A**：Grafana 顯示 CPU throttling 約 90%。看 cgroup `cpu.stat` 確認是 CFS quota。再看 vLLM log，發現它自動開了 7 條 OpenMP 執行緒，但 container limit 是 6。把綁核改成 6 條，並在量測腳本加暖機、改用計數器差值。
> **R**：吞吐量從 150.65 提升到 179.01 tok/s（+19%），p95 從 7.05 降到 5.97 秒，和 GCP 的 180.52 只差 0.8%。每百萬 token 成本約 US$0.91。

---

## 9. 還沒做的

- [ ] AMD 實驗（§5）：跑完填表。
- [ ] 開 ELB Support case，通過後 `create_load_balancer = true`，NGINX 前面掛 NLB。
- [ ] 隔天開 `activate_cost_allocation_tags = true`。
- [ ] 設好 GitHub secrets，讓 CI 真的跑 plan。
- [ ] 升級 Node 20 的 actions。
- [ ] 試 `VLLM_CPU_OMP_THREADS_BIND=0-4` 或 limit 7。
- [ ] Velero 從 GCP 搬到 AWS（Vault 先改成持久化）。
- [ ] **`make aws-destroy`**。
