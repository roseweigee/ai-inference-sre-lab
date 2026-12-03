# 用 Terraform 把 lab 搬到 AWS

> 狀態：Terraform 程式碼與 CI 已完成；**尚未在 AWS 上 apply**。實際跑過後填第 6 節。
> 注意：撰寫時的環境下載不到 AWS provider，所以 `terraform validate` 交給 GitHub Actions（`.github/workflows/terraform.yml`）跑。第一次 push 後請先看這個 job 是否綠燈。

## 1. 架構

```
                     Internet (只允許你的 IP)
                              │
                  NLB（2 個 AZ，TCP 80/443 直通）
                     ┌────────┴────────┐
               nginx-1 (AZ a)     nginx-2 (AZ c)      ← t4g.small (ARM)，TLS 終止、限流
                     └────────┬────────┘
                       NodePort 30080
         ┌────────────────────┴───────────────────┐
   k3s-server (m7a.xlarge, EIP)          k3s-agent-1 (m7a.2xlarge, Spot)
   control plane + 監控                    vLLM CPU 推論
                                                     │
                              S3：Terraform state、備份（生命週期分層）
```

## 2. 程式碼結構

```
infra/aws/
├── bootstrap/          # 只跑一次（本機 state）：state bucket + GitHub OIDC 唯讀角色
├── modules/
│   ├── network/        # VPC、2 個 public subnet、IGW、S3 gateway endpoint
│   ├── k3s-cluster/    # SG、IAM（SSM + 備份 bucket）、EC2（Spot 可選）、EIP、GPU 節點（預設 0）
│   ├── nginx-ha/       # NLB + 2 台 NGINX（跨 AZ）
│   ├── backup-bucket/  # 加密、版本控制、30 天→IA、90 天→Glacier IR、到期刪除
│   └── finops/         # 預算告警、成本分配標籤、異常偵測
├── envs/
│   ├── dev/            # 真的會 apply：Spot、1 個 agent、預算 US$50
│   └── prod/           # 不 apply：on-demand、2 個 agent、不同 CIDR；示範「環境只差輸入值」
├── templates/hosts.ini.tftpl   # Terraform output → Ansible inventory
└── render-inventory.sh
```

## 3. 設計決策（面試會問「為什麼」）

| 決策 | 理由 | 取捨 |
| --- | --- | --- |
| Remote state 放 S3，`use_lockfile = true` | 多人或 CI 同時 apply 時不會把 state 寫壞；Terraform 1.10 起 S3 可以自己鎖，不需要 DynamoDB | 需要 Terraform ≥ 1.10 |
| State bucket 開版本控制、`prevent_destroy` | state 壞了可以還原舊版本；避免誤刪 | — |
| CI 用 GitHub OIDC 取得臨時憑證 | GitHub 裡不存 AWS 金鑰；角色只限這個 repo、唯讀 | 要先跑 bootstrap |
| 節點放 public subnet | NAT Gateway 光開著就要錢；lab 用 SG 只開給自己的 IP | 正式環境應該放 private subnet + NAT／VPC endpoint |
| m7a（AMD EPYC Genoa） | 跟原本 GCP C3D 同一代 CPU，效能數字可以比較 | m7a 每個 vCPU 都是實體核心（沒有 SMT），CPU pinning 結果要重新解讀 |
| Spot（persistent + stop） | 便宜很多；中斷時停機保留硬碟，跟 GCP Spot 和節點故障演練一致 | 會被中斷；prod 用 on-demand |
| IMDSv2 強制、EBS 加密 | 防 SSRF 偷 instance 憑證；資料靜態加密 | — |
| `ignore_changes = [ami]` | Ubuntu 出新 AMI 時不會默默重建正在跑的節點 | 升級 OS 要刻意處理 |
| NodePort 只開給 NGINX 的 SG | 推論服務不直接暴露 | — |
| `--node-name` 固定為 inventory 名稱 | EC2 hostname 是 ip-10-…，不固定會跟 playbook 對不上（見 ANSIBLE.zh-TW.md） | — |

## 4. 第一次執行

```bash
# 0. 前置：AWS CLI 已登入（aws sts get-caller-identity）、Terraform ≥ 1.10
# 1. bootstrap（只做一次）
cd infra/aws/bootstrap && terraform init && terraform apply
#    記下 state_bucket 和 github_plan_role_arn
# 2. GitHub repo → Settings → Secrets：AWS_PLAN_ROLE_ARN、TF_STATE_BUCKET、LAB_SSH_PUBLIC_KEY、ALERT_EMAIL
# 3. dev 環境
cd ../envs/dev
cp backend.hcl.example backend.hcl            # 填 state bucket
cp terraform.tfvars.example terraform.tfvars  # 填你的 IP、SSH 公鑰、email
cd ../../../..
make aws-plan        # 看清楚會建什麼、多少台
make aws-apply
make inventory-aws   # 產生 ansible/inventory/hosts.ini
make cluster kubeconfig stack vllm-nodeport nginx
# 4. 用完一定要刪（Spot 也要錢；EIP 沒綁機器也收費）
make aws-destroy
```

**預算**：finops 模組會設 US$50／月的預算，50%、80%、100% 和預測超支時寄信。建好後到信箱確認 AWS Budgets 的訂閱信。

## 4.1 新帳號第一次 apply 會遇到的限制（實際踩過）

| 錯誤 | 原因 | 處理 |
| --- | --- | --- |
| `This AWS account currently does not support creating load balancers` | 新帳號預設不能建立 Load Balancer，要由 AWS 開通 | 開 Support case（Account and billing，免費方案也能開）。等待期間在 `terraform.tfvars` 設 `create_load_balancer = false`，用戶端直接連 nginx-1 |
| `Tag keys not found: Project` | 成本分配標籤要等**有標籤的資源被計費過一次**（約 24 小時）才查得到 | 第一次 apply 不啟用；隔天設 `activate_cost_allocation_tags = true` 再 apply |
| `Limit exceeded on dimensional spend monitor creation` | 一個帳號只能有一個 SERVICE 類型的異常偵測 monitor，新帳號 AWS 已經自動建好一個 | 不另外建立，把告警訂閱掛到既有的 monitor（`anomaly_monitor_arn`） |
| S3 lifecycle `'Days' in the Expiration action ... must be greater than ... Transition` | dev 的保存期限 30 天，不能晚於第 30 天才轉 Standard-IA | 保存期限短於轉換天數時，不建立轉換規則 |
| `Spot Instance Requests` 配額 8 vCPU | 新帳號配額低 | 控制面改 On-Demand（架構上也比較合理），並申請提高 Spot 配額 |

這些錯誤 `terraform validate` 都抓不到，因為它們取決於**帳號狀態、配額和 API 的商業規則**，只有真的 plan 或 apply 時才會出現。

## 5. 加分練習（做了可以講）

- 故意讓兩個終端機同時 `terraform apply`，看第二個被 lock 擋住的訊息。
- `terraform state list`、`terraform state show module.cluster.aws_instance.node["k3s-agent-1"]`。
- 在 AWS Console 手動改一個 SG 規則，再跑 `terraform plan` 看漂移（drift）怎麼顯示，用 apply 修回來。
- 把 `agent_count` 改成 2，看 plan 只新增一台、不動其他資源。

## 6. 實測紀錄（實際跑過後填）

- [ ] bootstrap 完成，state bucket 名稱：
- [ ] CI `terraform` workflow 綠燈（static + plan）：
- [ ] `make aws-apply` 花費時間：＿分鐘；建立資源數：＿
- [ ] `kubectl get nodes` 節點名稱正確
- [ ] 透過 NLB 呼叫 `/v1/completions` 成功
- [ ] 跟 GCP 版本比較：tokens/s ＿ vs ＿；p95 ＿ vs ＿
- [ ] 遇到的問題與解法：
- [ ] `make aws-destroy` 完成，Cost Explorer 當月花費：
