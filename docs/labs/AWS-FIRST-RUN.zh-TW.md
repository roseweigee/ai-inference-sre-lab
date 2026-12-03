# 用 Terraform + Ansible 把 LLM 推論平台搬上 AWS，並把 CPU 推論吞吐量提升 31%

**k3s · KServe · vLLM · AMD EPYC (m7a) · Terraform · Ansible · Kubernetes CPU Manager**

| 做了什麼 | 結果 |
|---|---|
| 從全新 AWS 帳號，用 Terraform 建網路、k3s、NGINX，Ansible 部署整套平台 | 5 個 make 指令重建 21 個 pod，可隨時 destroy / 重建 |
| 追查 CPU throttling（89%）的根因 | 開 CPU Manager static + Guaranteed QoS，throttling 降到 28% |
| 同機器、同成本比較 | 吞吐量 162 → **212 tok/s（+31%）**，p50 −24%，每百萬 token US\$1.01 → **US\$0.77** |

所有數字都來自 2026-12-03 當天的實測輸出，帳號 ID、IP 等資訊以佔位符取代。

相關文件：
- 架構與程式碼說明：[AWS-TERRAFORM.zh-TW.md](AWS-TERRAFORM.zh-TW.md)
- CPU pinning 理論：[CPU-PINNING.zh-TW.md](CPU-PINNING.zh-TW.md)
- 成本計算方法：[FINOPS.zh-TW.md](FINOPS.zh-TW.md)
- NGINX 前端：[NGINX-HA.zh-TW.md](NGINX-HA.zh-TW.md)

---

## 0. 一句話總結

從一個全新的 AWS 帳號開始，用 Terraform 建出網路、k3s 叢集和 NGINX 前端，再用 Ansible 把原本跑在 GCP 的整套 stack 原封不動部署上去（Vault、KServe、vLLM、監控）。結果是 vLLM 可以從公網經 NGINX 呼叫。

接著做基準測試時發現 CPU throttling 高達約 90%。追到根因：vLLM 自動綁了 7 條 OpenMP 執行緒，但 CPU limit 只有 6。

- **上午（應用層修正）**：改成綁 6 條，c=8 吞吐量 150.65 → 179.01 tok/s。但下午在壓測期間精確量測，發現這個設定**還是有 79–89% 的週期被 throttle**，治標不治本（§4.4）。
- **下午（kubelet 層修正）**：開 CPU Manager static policy + Guaranteed QoS，vLLM 拿到 6 顆獨佔核，自己算出「5 條推論執行緒 + 1 顆給 API server」。throttling 降到 **28%**，吞吐量 **212.15 tok/s**。比同一時段的 Burstable 設定高 **31%**，p50 延遲少 24%，也比 GCP 的 180.52 高 17.5%（§5.4）。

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
| 14:36 | `make cpu-topology` | 8 核共用一塊 L3：只有一個 CCX（§5.1） |
| 14:36–14:44 | CPU Manager 實驗前兩次嘗試 | agent 沒有 `/etc/rancher/k3s`、webhook 沒有 endpoint（§5.2、§5.3） |
| 14:49–15:03 | CPU Manager 實驗 A→D | static + Guaranteed：**212.15 tok/s**（§5.4） |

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
| 每小時成本 | 約 US\$0.59（見 §6） |

![兩個節點 Ready](img/aws/01-k3s-nodes-ready.png)

`INTERNAL-IP` 是 10.20.0.x，這是節點之間溝通用的位址（k3s 用 `--node-ip` 指定）。`EXTERNAL-IP` 是 `<none>`，因為 k3s 沒被告知公網 IP。

節點其實放在**公有子網路**、也有公網 IP（ssh 和 kubectl 要用），但 Security Group 只對 `admin_cidrs`（我自己的 IP）開 22 和 6443。為什麼不用私有子網路，見 §2.5。

### 2.1 整條流程

![從 Terraform 到 Ansible 的部署流程](img/aws/diagram-flow.png)

三層工具，每一層只管自己那一段：

| 層 | 工具 | 管什麼 | 狀態存在哪 |
|---|---|---|---|
| 基礎設施 | Terraform | VPC、子網路、SG、EC2、IAM、S3、預算 | S3 上的 tfstate |
| 主機設定 | Ansible | 裝套件、裝 k3s、加入叢集、NGINX 設定 | 沒有狀態，靠冪等（重跑結果一樣） |
| 叢集內 | Helm / kubectl（由 Ansible 呼叫） | 監控、Vault、KServe、vLLM | Kubernetes（k3s 預設用 SQLite） |

**為什麼要分三層，不全部用 Terraform 或全部用 Ansible**：

- **Terraform 擅長「宣告雲端資源」**。它記得自己建了什麼（state），可以算出「現在 vs 想要」的差異，`destroy` 能刪得乾淨。但它不適合 ssh 進機器裝軟體。
- **Ansible 擅長「進到機器裡做事」**。不需要在機器上裝 agent，只要 ssh。但它沒有 state，不知道上次建過哪些 EC2，拿來管雲端資源很容易留下孤兒資源。

### 2.2 為什麼用 `make` 包指令

每一步實際要打的指令又長又容易打錯：

```makefile
# Makefile（節錄）
ANSIBLE := ansible-playbook -i ansible/inventory/hosts.ini
export KUBECONFIG := $(CURDIR)/kubeconfig
export ANSIBLE_CONFIG := $(CURDIR)/ansible/ansible.cfg

TF_ENV ?= dev
TF := terraform -chdir=infra/aws/envs/$(TF_ENV)

aws-plan:
	$(TF) init -backend-config=backend.hcl -input=false
	$(TF) plan -out=tfplan

aws-apply:
	$(TF) apply tfplan

inventory-aws:
	./infra/aws/render-inventory.sh $(TF_ENV)

cluster:
	$(ANSIBLE) ansible/playbooks/site.yml

stack:
	$(ANSIBLE) ansible/playbooks/deploy-stack.yml
```

用 make 的理由：

1. **指令就是文件**。`make cluster` 比 `ansible-playbook -i ansible/inventory/hosts.ini ansible/playbooks/site.yml` 好記。打開 Makefile，就看得到這個專案能做哪些事。
2. **環境變數一次設對**。
   - `export KUBECONFIG := $(CURDIR)/kubeconfig`：用 make 跑的指令一定打到這個 repo 的叢集，不會誤打到 GCP 的舊叢集（§3.6 的坑）。
   - `export ANSIBLE_CONFIG`：一定用 repo 裡的 `ansible.cfg`，不會被家目錄的設定影響。
3. **同一套指令換環境**。`TF_ENV ?= dev` 是預設值，要操作 prod 就 `make aws-plan TF_ENV=prod`，指令完全一樣。
4. **把安全的做法變成唯一的做法**。`aws-plan` 一定 `plan -out=tfplan`，`aws-apply` 一定只套用那份檔案。照著 make 走，就不可能「沒看 plan 就 apply」。
5. **人和 CI 用同一套入口**。GitHub Actions 也可以呼叫同樣的 target，本機跑過的流程和 CI 一致。
6. **macOS、Linux 都內建**，不用多裝工具。

`.PHONY` 是告訴 make「這些 target 不是檔名」。不宣告的話，如果剛好有一個叫 `cluster` 的檔案存在，make 會以為「已經做好了」而跳過。

### 2.3 Terraform 程式碼

```
infra/aws/
├── bootstrap/          # 只跑一次：state bucket、GitHub OIDC
├── modules/            # 可重用的零件
│   ├── network/        ├── k3s-cluster/   ├── nginx-ha/
│   ├── backup-bucket/  └── finops/
├── envs/
│   ├── dev/            # 實際 apply 的環境：組合模組、填參數
│   └── prod/           # 同樣的模組，不同參數
├── templates/hosts.ini.tftpl
└── render-inventory.sh
```

**模組 vs 環境**：模組像函式，環境像呼叫函式的地方。dev 和 prod 用同一套模組，差別只在參數（機型、Spot 與否、預算）。改一個模組，兩個環境都會受益。

#### (1) Backend 與 provider：state 放哪、資源怎麼貼標籤

```hcl
# infra/aws/envs/dev/main.tf
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {                       # bucket 名稱從 backend.hcl 傳入，不寫死帳號 ID
    key          = "envs/dev/terraform.tfstate"
    use_lockfile = true                # S3 原生鎖：兩個人同時 apply，第二個會等
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project = local.project, Environment = local.env, Owner = var.owner
      CostCenter = "lab", ManagedBy = "terraform"
    }
  }
}
```

- **state 為什麼放 S3、不放本機**：
  - state 記錄「Terraform 建了哪些東西、ID 是什麼」，遺失就無法管理或刪除那些資源。
  - 放 S3 加上 versioning，筆電壞了不會遺失，寫壞了也能回到上一版。
  - CI 也讀得到。
- **`use_lockfile`**：避免兩個 apply 同時寫 state 把它弄壞。Terraform 1.10 以後不需要 DynamoDB 也能鎖。
- **`default_tags`**：所有資源自動帶上 Project、Environment 等標籤。這是 FinOps 的基礎，帳單才能按專案拆開來看，也一眼看得出哪些資源是 Terraform 管的。
- **`version = "~> 6.0"`**：允許 6.x 的小版本更新，但不會自動跳到 7.0 這種可能不相容的大版本。確切版本記在 `.terraform.lock.hcl`。

#### (2) 組合模組：output 接 input

![Terraform 模組怎麼接起來](img/aws/diagram-modules.png)

```hcl
module "network" {
  source = "../../modules/network"
  name   = local.name
  region = var.region
  cidr   = "10.20.0.0/16"
}

module "ingress" {
  source               = "../../modules/nginx-ha"
  vpc_id               = module.network.vpc_id              # ← network 的 output
  subnet_ids           = module.network.public_subnet_ids
  key_name             = module.cluster.key_name            # ← cluster 的 output
  allowed_client_cidrs = var.admin_cidrs                    # dev：只有我能打這個端點
  instance_count       = 2
  create_load_balancer = var.create_load_balancer           # 新帳號先 false（§3.5）
  # ...
}

module "cluster" {
  source                       = "../../modules/k3s-cluster"
  vpc_id                       = module.network.vpc_id
  subnet_ids                   = module.network.public_subnet_ids
  agent_count                  = 1
  use_spot                     = true
  allow_nodeports_from_ingress = true                       # plan 時就知道的 bool（§3.4）
  ingress_security_group_id    = module.ingress.security_group_id   # ← ingress 的 output
  backup_bucket_arn            = module.backups.arn
  # ...
}
```

注意 `ingress` 用到 `cluster` 的 key_name，`cluster` 也用到 `ingress` 的 SG id。看起來像循環依賴，但 Terraform 是在**資源層級**排順序，不是模組層級：

- key pair → NGINX 機器。
- NGINX 的 SG → 節點 SG 的那條規則。

這兩條路徑沒有交叉，所以沒有循環。

#### (3) 網路：VPC、子網路、S3 endpoint

```hcl
# infra/aws/modules/network/main.tf
resource "aws_subnet" "public" {
  count                   = var.az_count
  vpc_id                  = aws_vpc.this.id
  availability_zone       = local.azs[count.index]
  cidr_block              = cidrsubnet(var.cidr, 8, count.index)  # /16 → 10.20.0.0/24, 10.20.1.0/24
  map_public_ip_on_launch = true
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id       # 對外走 IGW，不建 NAT（§2.5）
  }
}

# 免費的 gateway endpoint：到 S3 的流量（備份、模型）不出 AWS 網路
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.public.id]
}
```

- `cidrsubnet(var.cidr, 8, count.index)`：從 /16 切出第 N 個 /24。加 AZ 只要改 `az_count`，不用手算網段。
- 機器的 subnet 是 `subnet_ids[0]`，也就是只用一個 AZ：單一 server 的 k3s 本來就不是多 AZ 架構，放兩個 AZ 只會多出跨 AZ 流量費。

#### (4) EC2 節點：Spot、IMDSv2、加密

```hcl
# infra/aws/modules/k3s-cluster/main.tf
locals {
  nodes = merge(
    { "k3s-server" = { type = var.server_instance_type, disk = 60, role = "server" } },
    { for i in range(var.agent_count) :
      "k3s-agent-${i + 1}" => { type = var.agent_instance_type, disk = 80, role = "agent" } },
  )
}

resource "aws_instance" "node" {
  for_each             = local.nodes                       # 用名稱當 key，不用 count
  ami                  = data.aws_ami.ubuntu.id            # 自動找最新的 Ubuntu 24.04
  instance_type        = each.value.type
  iam_instance_profile = aws_iam_instance_profile.node.name

  dynamic "instance_market_options" {
    # server 預設 On-Demand：API server 被 Spot 收回，整個叢集就停了
    for_each = var.use_spot && (each.value.role != "server" || var.server_use_spot) ? [1] : []
    content {
      market_type = "spot"
      spot_options {
        spot_instance_type             = "persistent"   # 被收回後會自動再開
        instance_interruption_behavior = "stop"         # 停機保留磁碟，不是直接刪掉
      }
    }
  }

  metadata_options {
    http_tokens                 = "required"   # 只允許 IMDSv2，擋 SSRF 偷 metadata 憑證
    http_put_response_hop_limit = 2            # 讓節點上的容器也能用 IMDS
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = each.value.disk
    encrypted   = true
  }

  lifecycle {
    ignore_changes = [ami]   # Ubuntu 出新 AMI 時，不要把正在跑的節點砍掉重建
  }
}

resource "aws_eip" "server" {          # server 固定 IP：kubeconfig 和 --tls-san 都指向它
  domain   = "vpc"
  instance = aws_instance.node["k3s-server"].id
}
```

- **`for_each` 而不是 `count`**：
  - 用 `count` 的話，資源靠索引辨識（`node[0]`、`node[1]`）。刪掉中間一台，後面的索引全部往前移，Terraform 會以為它們「變了」而重建。
  - 用名稱當 key（`node["k3s-agent-1"]`），增刪任何一台都不影響其他台。
- **`dynamic` 區塊**：`for_each = [1]` 就產生一個 `instance_market_options`，`[]` 就不產生。用同一份程式碼表達「有的機器 Spot、有的不是」。
- **`ignore_changes = [ami]`**：`data.aws_ami` 每次都抓最新版。沒有這行的話，Ubuntu 一出新映像，下一次 apply 就會重建所有節點。
- **為什麼 server 要 EIP**：kubeconfig 和 k3s 的 TLS 憑證都綁 server 的公網 IP。機器 stop/start 後 IP 會變，沒有 EIP 就連不上。agent 用私網 IP 連 server，所以不需要。

#### (5) Security Group：用身分而不是用 IP

```hcl
resource "aws_vpc_security_group_ingress_rule" "intra_cluster" {
  security_group_id            = aws_security_group.nodes.id
  referenced_security_group_id = aws_security_group.nodes.id   # 同一個 SG 的成員互通
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "admin_ssh" {
  for_each          = toset(var.admin_cidrs)       # 每個管理 IP 一條規則
  security_group_id = aws_security_group.nodes.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_ingress_rule" "from_ingress" {
  count                        = var.allow_nodeports_from_ingress ? 1 : 0
  security_group_id            = aws_security_group.nodes.id
  referenced_security_group_id = var.ingress_security_group_id   # 來源是 NGINX 的 SG
  ip_protocol                  = "tcp"
  from_port                    = 30000
  to_port                      = 32767                            # NodePort 範圍
}
```

| 規則 | 來源 | 埠 | 用途 |
|---|---|---|---|
| `intra_cluster` | 同一個 SG | 全部 | 節點之間：flannel VXLAN、kubelet、API |
| `admin_ssh` | `admin_cidrs` | 22 | Ansible ssh |
| `admin_api` | `admin_cidrs` | 6443 | Mac 上的 kubectl |
| `from_ingress` | NGINX 的 SG | 30000–32767 | 只有 NGINX 能打 NodePort |

`referenced_security_group_id` 的意思是「掛著那個 SG 的任何機器」。NGINX 換機器、換 IP，規則都不用改。

#### (6) 交接給 Ansible：output 直接產生 inventory

```hcl
# infra/aws/envs/dev/outputs.tf
output "ansible_inventory" {
  value = templatefile("${path.module}/../../templates/hosts.ini.tftpl", {
    nodes = module.cluster.nodes
    nginx = module.ingress.instances
  })
}

output "endpoint" {   # 有 NLB 用 NLB，沒有就退回 nginx-1
  value = "https://${coalesce(module.ingress.nlb_dns_name,
                              values(module.ingress.instances)[0].public_ip)}/v1/completions"
}
```

```
# infra/aws/templates/hosts.ini.tftpl（節錄）
[server]
%{ for name, n in nodes ~}
%{ if n.role == "server" ~}
${name} ansible_host=${n.public_ip} private_ip=${n.private_ip}
%{ endif ~}
%{ endfor ~}
```

```bash
# infra/aws/render-inventory.sh
terraform -chdir="infra/aws/envs/$ENV" output -raw ansible_inventory > ansible/inventory/hosts.ini
```

- 每台機器兩個 IP：
  - `ansible_host`：公網，Mac 用它 ssh 進去。
  - `private_ip`：私網，叢集互連和 NGINX upstream 用它。
- **為什麼不手寫 inventory**：Spot 機器被收回再開時，公網 IP 會變。由 Terraform 產生，state 就是唯一的真相來源。**每次 apply 之後都要重跑 `make inventory-aws`**。
- `~` 是「去掉這行模板語法留下的換行」，產生的檔案才不會多出一堆空行。

### 2.4 Ansible 程式碼

```
ansible/
├── ansible.cfg
├── inventory/
│   ├── hosts.ini            # make inventory-aws 產生，不手改
│   └── group_vars/all.yml   # 所有主機共用的變數
├── playbooks/               # site / fetch-kubeconfig / deploy-stack / vault-secret / nginx / cpu-manager ...
└── templates/nginx-vllm.conf.j2
```

#### (1) 設定與共用變數

```ini
# ansible/ansible.cfg
[defaults]
inventory = inventory/hosts.ini
host_key_checking = False     # lab 機器常重建，host key 每次都不同
forks = 10                    # 同時對 10 台機器執行
[ssh_connection]
pipelining = True             # 減少 ssh 來回次數，跑得比較快
```

```yaml
# ansible/inventory/group_vars/all.yml
k3s_version: v1.30.6+k3s1
k3s_server_ip: "{{ hostvars[groups['server'][0]].private_ip }}"         # agent 用私網連 server
k3s_server_public_ip: "{{ hostvars[groups['server'][0]].ansible_host }}" # kubeconfig 用公網
inference_namespace: llm
```

`hostvars[groups['server'][0]]` 的意思是「inventory 裡 server 群組第一台的變數」。IP 從 inventory 推出來，所以這個檔案永遠不用改。

#### (2) `site.yml`：裝 k3s、組叢集

```yaml
- name: Common node prep
  hosts: k3s                    # server + agents
  become: true
  tasks:
    - name: Disable swap (kubelet requirement)
      ansible.builtin.command: swapoff -a

- name: Install k3s server
  hosts: server
  become: true
  tasks:
    - name: Install k3s server
      ansible.builtin.shell: >
        curl -sfL https://get.k3s.io |
        INSTALL_K3S_VERSION={{ k3s_version }}
        sh -s - server
        --tls-san {{ k3s_server_public_ip }}
        --node-ip {{ private_ip }}
        --node-name {{ inventory_hostname }}
        --disable traefik
        --write-kubeconfig-mode 644
      args:
        creates: /usr/local/bin/k3s          # 已經裝過就跳過（冪等）

    - name: Read node token
      ansible.builtin.slurp:
        src: /var/lib/rancher/k3s/server/node-token
      register: node_token

    - name: Share token with agents
      ansible.builtin.set_fact:
        k3s_token: "{{ node_token.content | b64decode | trim }}"

- name: Join agents (CPU and GPU)
  hosts: agents:gpu_agents
  become: true
  tasks:
    - name: Install k3s agent
      ansible.builtin.shell: >
        curl -sfL https://get.k3s.io |
        INSTALL_K3S_VERSION={{ k3s_version }}
        K3S_URL=https://{{ k3s_server_ip }}:6443
        K3S_TOKEN={{ hostvars[groups['server'][0]].k3s_token }}
        sh -s - agent --node-ip {{ private_ip }} --node-name {{ inventory_hostname }}
      args:
        creates: /usr/local/bin/k3s-agent-uninstall.sh
```

| 參數 / 寫法 | 為什麼 |
|---|---|
| `INSTALL_K3S_VERSION` | 釘版本，每次重建結果一致；升版走 `make upgrade` |
| `--tls-san <公網 IP>` | API server 憑證要包含公網 IP，Mac 的 kubectl 才能驗證 TLS |
| `--node-ip <私網 IP>` | 叢集內部走私網 |
| `--node-name` | 用 inventory 名稱，不用 AWS 的 `ip-10-20-0-x`。重建機器後才不會冒出新節點、舊的永遠 NotReady |
| `--disable traefik` | 入口統一由外部 NGINX 處理 |
| `slurp` + `set_fact` | 從 server 讀出 join token 存成變數，agent 用 `hostvars` 取用。token 不會落地到 Mac |
| `creates:` | 冪等：檔案已存在就跳過，`make cluster` 可以放心重跑 |

最後一個 play 會等所有節點 Ready，並給 server 打 `NoSchedule` taint，讓工作負載只跑在 agent 上。副作用見 §5.3。

#### (3) `fetch-kubeconfig.yml`：讓 Mac 能管叢集

```yaml
- name: Fetch kubeconfig to the repo root
  hosts: server
  become: true
  tasks:
    - name: Fetch
      ansible.builtin.fetch:
        src: /etc/rancher/k3s/k3s.yaml
        dest: "{{ kubeconfig_local }}"
        flat: true
    - name: Point it at the public IP
      ansible.builtin.replace:
        path: "{{ kubeconfig_local }}"
        regexp: 'https://127.0.0.1:6443'
        replace: "https://{{ k3s_server_public_ip }}:6443"
      delegate_to: localhost       # 這一步在 Mac 上執行，改的是 Mac 上的檔案
      become: false
```

`delegate_to: localhost`：play 的對象是 server，但這個 task 改到 Mac 本機執行。

#### (4) `deploy-stack.yml`：用 Helm 裝平台

```yaml
- name: cert-manager (required by KServe webhooks)
  kubernetes.core.helm:
    name: cert-manager
    chart_ref: jetstack/cert-manager
    release_namespace: cert-manager
    create_namespace: true
    values: { crds: { enabled: true } }
    wait: true                         # 等它真的 Ready 才往下

- name: KServe controller in RawDeployment mode
  kubernetes.core.helm:
    name: kserve
    chart_ref: oci://ghcr.io/kserve/charts/kserve
    chart_version: "{{ kserve_version }}"
    release_namespace: kserve
    values:
      kserve:
        controller:
          deploymentMode: RawDeployment   # 不裝 Knative / Istio，直接產生 Deployment + Service
        modelmesh:
          enabled: false
    wait: true
  register: kserve_install
  retries: 5                              # 第一次裝會跟 cert-manager 的 CA 注入搶時間
  delay: 20
  until: kserve_install is succeeded
```

完整順序與原因：

| 順序 | 元件 | 為什麼在這個位置 |
|---|---|---|
| 1 | kube-prometheus-stack | 先有監控，後面的元件一起來就有指標 |
| 2 | Loki + Promtail | 集中 log |
| 3 | Vault（dev mode） | 放 API key。dev mode 資料在記憶體，只適合 lab |
| 4 | cert-manager | KServe 的 webhook 需要它簽的 TLS 憑證 |
| 5 | KServe CRDs → controller | 先讓 API server 認得 `InferenceService` 型別，再裝 controller |
| 6 | `vault-secret.yml` | 產生並同步 API key |
| 7 | vLLM InferenceService + PodMonitor | 最後才部署模型 |
| 8 | 等 isvc Ready（最多 900 s） | 第一次要拉映像、下載模型 |

- **`wait: true`**：等 Helm release 的資源都 Ready 才回傳，下一個元件才不會撞到「依賴還沒起來」。
- **`retries` / `until`**：記錄在程式碼註解裡的真實問題。KServe chart 第一次安裝時，cert-manager 還沒把 CA 寫進 webhook 設定，會報 `unable to parse bytes as PEM block`，等 20 秒重試就好。用重試處理已知的競爭，而不是叫人手動重跑。

**跑完之後叢集裡有什麼**（`kubectl get pods -A`，15:16 實測）：

![make cluster + make stack 跑完後的所有 pod](img/aws/23-all-pods-after-ansible.png)

這 21 個 pod **沒有一個是手動 `kubectl apply` 或 `helm install` 建的**，全部來自兩個 Ansible 指令：

| 命名空間 | Pod | 由誰建立 |
|---|---|---|
| kube-system | coredns、local-path-provisioner、metrics-server | `make cluster`（site.yml）裝 k3s 時，k3s 內建附帶 |
| monitoring | prometheus、alertmanager、grafana、operator、kube-state-metrics、node-exporter ×2 | `make stack` → Helm chart kube-prometheus-stack |
| monitoring | loki、loki-gateway、loki-canary、promtail ×2 | `make stack` → Helm chart Loki + Promtail |
| vault | vault-0 | `make stack` → Helm chart Vault（dev mode） |
| cert-manager | cert-manager、cainjector、webhook | `make stack` → Helm chart cert-manager |
| kserve | kserve-controller-manager | `make stack` → Helm chart KServe（RawDeployment） |
| llm | vllm-cpu-predictor | `make stack` → 套用 InferenceService，KServe controller 再依它產生 Deployment |

幾個值得注意的地方：

- **DaemonSet 會自動每個節點一份**：node-exporter 和 promtail 各有 2 個，因為叢集有 2 個節點（server + agent）。Ansible 只裝一次 chart，副本數由 Kubernetes 決定。
- **vLLM 不是 Ansible 直接建的**：Ansible 只送出一個 `InferenceService`（「我要一個 vLLM 推論服務」），由 KServe controller 翻譯成 Deployment、Service。這就是 Operator 模式：宣告想要的結果，由 controller 負責達成。
- **AGE 只有 12–18 分鐘**：不是剛裝好，而是下午的 CPU Manager 實驗 drain 了 agent 好幾次，pod 被重新排程。vLLM 的 `78449c779f` 是實驗結束後還原回原本設定的版本。
- **全部 `Running`、`RESTARTS 0`**：drain 和還原之後，平台元件都自己恢復了，不需要人工介入。

**重建一次的成本**：`make aws-destroy` 之後，下次只要 `make aws-apply → inventory-aws → cluster → kubeconfig → stack`，同樣這 21 個 pod 會一模一樣地回來。這就是把基礎設施和平台都寫成程式碼的價值：環境可以隨時丟掉、隨時重建，不怕「只有某台機器上手動改過的設定」。

#### (5) `vault-secret.yml`：Vault 是 API key 的唯一來源

```yaml
- name: Check whether a key already exists
  ansible.builtin.uri:
    url: "{{ vault_addr }}/v1/{{ vault_secret_path }}"
    headers: { X-Vault-Token: "{{ vault_token }}" }
    status_code: [200, 404]
  register: existing

- name: Write a new random API key to Vault (only if missing)
  ansible.builtin.uri:
    url: "{{ vault_addr }}/v1/{{ vault_secret_path }}"
    method: POST
    headers: { X-Vault-Token: "{{ vault_token }}" }
    body_format: json
    body:
      data:
        api_key: "{{ lookup('ansible.builtin.password', '/dev/null', length=40, chars=['ascii_letters', 'digits']) }}"
  when: existing.status == 404          # 冪等：已經有 key 就不換
  no_log: true                          # 不把 key 印到輸出

- name: Sync to Kubernetes Secret
  kubernetes.core.k8s:
    state: present
    definition:
      apiVersion: v1
      kind: Secret
      metadata: { name: vllm-api-key, namespace: "{{ inference_namespace }}" }
      stringData:
        api-key: "{{ vllm_api_key }}"
  no_log: true
```

- 直接呼叫 Vault 的 HTTP API（KV v2），不用另外裝 Python 套件 `hvac`。
- `no_log: true`：key 不會出現在 Ansible 輸出或 CI log 裡。
- `when: existing.status == 404`：只有沒有 key 時才產生，重跑不會換 key，用戶端也不會突然失效。

#### (6) `nginx.yml` + 樣板：入口層

```yaml
- name: Site config
  ansible.builtin.template:
    src: ../templates/nginx-vllm.conf.j2
    dest: /etc/nginx/sites-available/vllm.conf
  notify: Reload nginx                  # 設定有變才 reload，沒變就不動

- name: Validate config before any reload
  ansible.builtin.command: nginx -t     # 語法錯誤就在這裡失敗，不會 reload 壞掉的設定
```

```nginx
# ansible/templates/nginx-vllm.conf.j2（節錄）
limit_req_zone $binary_remote_addr zone=per_ip:10m rate={{ nginx_rate_limit }};

upstream vllm {
{% for host in groups['agents'] %}
    server {{ hostvars[host].private_ip }}:30080 max_fails=3 fail_timeout=10s;
{% endfor %}
    keepalive 16;
}

server {
    listen 443 ssl http2 default_server;   # nginx 1.24 還不支援 `http2 on;`
    location /v1/ {
        limit_req zone=per_ip burst=20 nodelay;
        proxy_pass http://vllm;
        proxy_read_timeout 300s;              # 長的生成請求
        proxy_buffering off;                  # token 產生一個就送一個（streaming）
        proxy_next_upstream error timeout http_502 http_503;
        proxy_next_upstream_tries 2;
    }
}
```

- **upstream 用 Jinja 迴圈產生**：agent 加到 3 台，只要重跑 `make inventory-aws` 和 `make nginx`，upstream 就會自動變成 3 行。
- **`handler` + `notify`**：只有設定檔真的變了才 reload。重跑 playbook 不會無謂地中斷連線。
- **`nginx -t` 先驗證**：設定寫錯時 playbook 在這裡失敗，正在跑的 NGINX 不受影響。
- **`proxy_buffering off`**：LLM 是一個 token 一個 token 吐出來的，開著 buffering 會等整段回應完才送，使用者看到的首字延遲會變長。

### 2.5 一個請求怎麼走

![一個請求怎麼走](img/aws/diagram-request.png)

**為什麼用公有子網路，而不是私有子網路加 NAT**：

- 私有子網路的節點要上網（拉映像、下載模型）就要 NAT Gateway。NAT 每小時固定收費，經過它的每 GB 流量還要另收處理費。這個 lab 每次重建都要重新下載映像和模型，這筆費用跑不掉。
- 這是 lab，所以選擇：公有子網路加嚴格的 SG（22 和 6443 只開給我的 IP，NodePort 只開給 NGINX）。
- **正式環境**會改成私有子網路，用 NAT 或 VPC endpoint 出網，ssh 改用 SSM Session Manager。節點的 IAM role 已經掛了 `AmazonSSMManagedInstanceCore`，就是為此預留的。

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
| CPU Throttling（圖上） | 壓測期間整段 **90% 以上** | 峰值約 **25%** |
| CPU Usage | 爬到貼著 limit 6 | 約 0.9 |
| 壓測長度 | c=1→2→4→8 連跑約 10 分鐘 | 兩輪 c=8，每輪約半分鐘 |

讀圖要注意：

> **更正（下午實測後補上）**：右圖的 25% 是假象，不能拿來證明 throttling 解決了。
>
> - 修正後的壓測只有半分鐘，Grafana 的 5 分鐘 rate 視窗把它和前後的閒置時間平均在一起，所以 throttling 和 CPU 用量（0.9 核）都被大幅稀釋。
> - 下午的腳本只在壓測期間取 `cpu.stat` 差值。**同樣的 bind 0-5 設定，壓測期間的 throttling 是 79–89%**（§5.4 的 A、B）。
> - 所以上午的修正是對的方向（執行緒數不該超過 limit），但只綁 6 條還不夠：API server、tokenizer 這些程序也在同一個 container 裡搶這 6 核的配額。
>
> 這張圖留在這裡，是當作「短壓測不要看 Grafana rate」的實例。

修正前的左圖是可信的：那次壓測連跑約 10 分鐘，rate 視窗內幾乎都是負載，CPU 用量一直貼著 limit，九成的 CFS 週期被暫停。

**為什麼第一次比較慢**：重啟後的暖機效應。

- PyTorch inductor 會對還沒編譯過的形狀做編譯，prefix cache 是空的，記憶體配置也還沒穩定。
- 第一次 p95 7.398 s 甚至比修正前還高，就是被前幾個冷請求拉高的。
- 所以 `bench/lib.sh` 現在每次量測前都先跑 16 個請求暖機，結果丟掉不算。

**修正後還有沒有 throttling**：有，而且比當時以為的多。

- 上午手動取 `cpu.stat` 差值：(1309 − 560) / (7051 − 4679) = 749 / 2372 = 31.6%。但這兩次取值之間有大段閒置時間，閒置時 throttle 次數幾乎為零，把比例拉低了。
- 下午只在壓測期間取差值，同樣設定是 **79–89%**（§5.4）。
- 原因：API server 程序（HTTP、tokenize）也在同一個 container 裡，和 6 條 OMP 執行緒一起搶 6 核的配額。
- 也就是說，**上午 150.65 → 179.01 的進步有一部分是量測誤差**：下午同樣設定只跑出 162.23（§5.4 的 A），同設定跑兩次就差了約 10%。

### 4.5 跟 GCP 比

| 環境 | 機型 | c=8 tok/s | p50 (s) |
|---|---|---|---|
| GCP（之前） | C3D（AMD Genoa） | 180.52 | 5.653 |
| AWS（上午，bind 0-5） | m7a.2xlarge（AMD Genoa） | 179.01 | 5.690 |
| AWS（下午，static + Guaranteed） | m7a.2xlarge（AMD Genoa） | **212.15** | **4.818** |

上午修正後和 GCP 差不多（差 0.8%）。下午改用 CPU Manager 後，比 GCP 高 17.5%。**同一套 manifest 換雲端效能可以重現，前提是 CPU 設定要和節點對齊。**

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

結果在 §5.4。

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

### 5.3b 還原時腳本認錯「新」pod

- **現象**：實驗結束、套回原本的 isvc 設定後，新 pod 一直 Pending，舊 pod（Guaranteed 6 核）一直 Running，腳本卡著不動。
- **根因**：
  - 腳本用「最新建立的 ReplicaSet」判斷哪個是新版。
  - 但還原用的 pod 樣板和早上的一模一樣，Deployment 會**重用早上那個舊的 ReplicaSet**（把它的副本數調回 1），不會建新的。
  - 所以「最新建立的」反而是實驗用的 static 版本。腳本以為它是新版，就一直等另一個 pod 消失，死結解除機制也刪錯對象。
- **修法**：改看 Deployment 的 `deployment.kubernetes.io/revision` annotation，找 revision 相同的 ReplicaSet。這個 annotation 永遠指向 Deployment 目前要滾動到的版本，不管 ReplicaSet 是新建還是重用。
- **學到**：`kubectl rollout undo` 也是同一個機制，回滾就是「把舊 ReplicaSet 調回來」。判斷版本要看 revision，不能看建立時間。

### 5.4 CPU Manager 結果（14:49–15:03 實測）

設定：c=8、每個案例 80 個請求、先暖機 16 個請求不算。壓測工具是跑在 k3s-server 上的 Job，不經過筆電網路。throttled 是**只在壓測期間**取 `cpu.stat` 差值算出來的。

| 案例 | Policy | QoS | 實際 cpuset | OMP 執行緒 | 鄰居 | tok/s | p50 (s) | p95 (s) | throttled |
|---|---|---|---|---|---|---|---|---|---|
| A | none | Burstable 4/6 | 0-7（共享） | 0–5（6 條） | 安靜 | 162.23 | 6.367 | 6.484 | 89.0% |
| B | none | Burstable 4/6 | 0-7（共享） | 0–5（6 條） | 吵 | 172.20 | 5.972 | 6.049 | 79.2% |
| C | static | Guaranteed 6/6 | **1-6（獨佔）** | 1–5（5 條） | 吵 | 208.94 | 4.881 | 5.060 | 29.3% |
| D | static | Guaranteed 6/6 | **1-6（獨佔）** | 1–5（5 條） | 安靜 | **212.15** | **4.818** | **4.881** | **28.2%** |

80 個請求全部成功，4 個案例都沒有錯誤。

![A、B：policy none](img/aws/21-cpumanager-A-B.png)
![C、D：policy static](img/aws/22-cpumanager-C-D.png)

每個案例下面那行是腳本記錄的狀態：`標籤|設定|QoS|Cpus_allowed_list|OMP 核心|throttled 比例`。

**結果 1：static + Guaranteed 大勝。**

- D 對 A：吞吐量 **+30.8%**，p50 **−24.3%**，p95 **−24.7%**。
- C 對 B（都有吵鄰居）：吞吐量 +21.3%。
- throttling 從 79–89% 降到 28–29%。

**為什麼**：關鍵在 cpuset 改變了 vLLM「看到」的 CPU 數量。

1. policy none 時，pod 的 `Cpus_allowed_list` 是 **0-7**，vLLM 以為自己有 8 顆核可用。我們手動綁了 6 條 OMP 執行緒，但 API server 程序還要用 CPU，總需求超過 limit 6，每個 CFS 週期都被暫停。
2. static policy 時，kubelet 給 Guaranteed pod **獨佔的 1-6**（CPU 0 是 `reserved-cpus`，留給系統和 k3s）。vLLM 的 auto 模式看到只有 6 顆，自己切成「**5 條 OMP 推論執行緒（1–5）+ 1 顆（6）給 API server**」。總需求剛好塞進配額，throttling 大幅下降。
3. 獨佔核也代表其他 pod 不會被排到 1-6，OMP 執行緒不會被搬來搬去，L1/L2 cache 比較熱。

**結果 2：吵鄰居在這兩種設定下都沒造成明顯影響。**

- C 對 D 只差 1.5%，符合「獨佔核不受鄰居影響」的預期。
- 但 **B 也沒有比 A 慢，反而快了 6%**，這跟預期（B 會慢很多）不符。原因：
  - 鄰居 `stress-ng` 開 6 個 worker，但 `requests` 只有 **100m**。vLLM 的 requests 是 4 CPU。
  - CPU 不夠分時，Linux CFS 按 `cpu.weight`（由 requests 換算）分配，比例大約 4000 : 100，vLLM 幾乎拿到它要的全部 CPU。
  - 所以在 policy none 下，**requests 已經在保護 vLLM**。真正拖慢它的是自己的 limit 造成的 throttling，不是鄰居。
  - B 比 A 快的 6% 落在量測誤差內：上午同樣是 A 的設定跑出 179.01，下午只有 162.23。
- **要讓吵鄰居真的影響 policy none 的 pod**，鄰居的 requests 要接近對方（例如也是 4 CPU）。這是下一輪可以補的實驗。

**結果 3：CPU 0 的保留是有作用的。** D 的 cpuset 是 1-6 而不是 0-5，表示 `reserved-cpus=0` 生效，系統程序、kubelet、kube-proxy 和網路中斷不會跟推論執行緒搶同一顆核。

**代價**：

- Guaranteed 要求 requests = limits，這 6 顆核就算閒置也不能給別人用，節點的裝箱密度下降。
- 切換 policy 要 drain 節點，而且要刪掉 kubelet 的 `cpu_manager_state`，所以只適合在節點建立時就決定好，不適合線上頻繁切換。
- 適合：延遲敏感、CPU 密集、長時間佔用的工作負載，像推論服務。不適合：大量小型、突發性的服務。

**每百萬 token 成本**（同 §6.2 的配置，每小時 US\$0.5874）：

| 設定 | tok/s | 每 1M token |
|---|---|---|
| 上午：auto 綁核 | 150.65 | 約 US\$1.08 |
| 下午 A：Burstable + bind 0-5 | 162.23 | 約 US\$1.01 |
| 下午 D：static + Guaranteed | 212.15 | **約 US\$0.77** |

同樣的機器、同樣的錢，只改 kubelet 的 CPU 分配方式，每百萬 token 便宜約 24%。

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
| 現在的配置（agent Spot） | US\$0.587 | 約 US\$0.91 |
| 全部 On-Demand | US\$0.942 | 約 US\$1.46 |

**這個數字的前提與漏算**：

- 假設 **100% 使用率**。實際上沒流量時也在付錢，使用率 30% 時成本約變 3 倍。
- 沒算 public IPv4（每個 US\$0.005/h）、EBS、跨 AZ 流量、CloudWatch。
- `cost_per_token.py --spot-scope agents` 就是照這個配置算的；`--spot-scope all` 是假設全部都用 Spot。

### 6.3 為什麼一定要 destroy

- 這套放一個月：0.5874 × 730 ≈ **US\$430**，預算只有 US\$30。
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
   - 應用層手動綁核只解決一半；**CPU Manager static + Guaranteed** 讓應用看到正確的 CPU 數量，才真正解決：throttling 89% → 28%，吞吐量 +31%。
   - 偵測方法：`cpu.stat` 的 `nr_throttled/nr_periods`（只取壓測期間），加上 `/proc/self/status` 的 `Cpus_allowed_list` 和應用印出的綁核資訊。
2. **requests 和 limits 的作用不一樣**：requests 決定 CPU 不夠分時的權重（保護你不被鄰居搶），limits 決定你最多能用多少（用太多會被 throttle）。這次真正傷效能的是自己的 limit，不是鄰居。
3. **新帳號限制要做成開關**：ELB、cost allocation tag、anomaly monitor、配額都是帳號狀態，不是 code 的錯。用變數控制，同一份模組才能在所有帳號跑。
4. **Terraform 的 plan-time vs apply-time**：`count`/`for_each` 不能依賴 apply 後才知道的值。
5. **IAM 許可範圍 ≠ 許可政策**：有效權限是交集。
6. **量測紀律**：
   - 暖機要丟掉。
   - 短測不要信 Grafana 的 rate，用計數器差值，而且只取負載期間（上午的 31.6% 和 Grafana 的 25% 都因為混入閒置時間而偏低）。
   - 壓測工具放在叢集內，排除網路抖動。
   - 同一條件跑兩次以上。
7. **容量不足時 rolling update 會死結**：留 headroom 或用 Recreate。
8. **drain 會帶走控制面元件**：KServe controller 被趕走時 webhook 沒有 endpoint，叢集「讀得到、寫不進去」。
9. **這是 Replatform 不是 Migration**：應用和部署工具不變，只換底層平台。真正的遷移還要搬狀態（Vault 資料、PV），下一步用 Velero 做。

一分鐘摘要（STAR）：

> **S**：把一套原本跑在 GCP 的 LLM 推論 lab 用 Terraform 搬到 AWS，基準測試發現吞吐量比 GCP 低約 17%。
> **T**：找出原因並修正，要能用數據證明。
> **A**：Grafana 顯示 CPU throttling 約 90%。看 cgroup `cpu.stat` 確認是 CFS quota。再看 vLLM log，發現它自動開了 7 條 OpenMP 執行緒，但 container limit 是 6。先在應用層把綁核改成 6 條，但只在負載期間量測後發現 throttling 仍有 79–89%。根本原因是 pod 看得到整台 8 顆核，算錯了自己能用多少。改開 kubelet CPU Manager static policy + Guaranteed QoS，讓 pod 拿到 6 顆獨佔核。量測腳本也改成：叢集內壓測、暖機不算、只取負載期間的計數器差值。
> **R**：吞吐量從同時段 Burstable 的 162.23 提升到 212.15 tok/s（+31%），p50 從 6.37 降到 4.82 秒，throttling 從 89% 降到 28%，比 GCP 的 180.52 高 17.5%。每百萬 token 成本從約 US\$1.01 降到 US\$0.77。

---

## 9. 還沒做的

- [x] CPU Manager 實驗（§5.4）。
- [ ] CCX 實驗：需要 m7a.4xlarge 以上（等 Spot 配額）。
- [ ] 吵鄰居實驗加強：鄰居 requests 拉到 4 CPU，驗證 policy none 下的干擾。
- [ ] 開 ELB Support case，通過後 `create_load_balancer = true`，NGINX 前面掛 NLB。
- [ ] 隔天開 `activate_cost_allocation_tags = true`。
- [ ] 設好 GitHub secrets，讓 CI 真的跑 plan。
- [ ] 升級 Node 20 的 actions。
- [ ] Burstable 下試 `VLLM_CPU_OMP_THREADS_BIND=0-4`，對照 static 的「5+1」是不是同樣效果。
- [ ] Velero 從 GCP 搬到 AWS（Vault 先改成持久化）。
- [ ] **`make aws-destroy`**。
