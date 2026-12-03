# FinOps：AWS 上 LLM 推論的成本實測

**AWS Pricing API · Spot vs On-Demand · 每百萬 token 成本 · AWS Budgets · Cost Anomaly Detection · 成本分攤標籤**

| 做了什麼 | 結果 |
|---|---|
| 用 AWS API 抓即時價格，算出每百萬 token 的成本 | 同一台機器：預設設定 US\$1.08 → CPU 調校後 **US\$0.77**（−29%） |
| 比較三個成本槓桿：CPU 調校、Spot、使用率 | 影響最大的是**使用率**：機器只忙 30% 的時間，每個 token 貴 3.3 倍 |
| 用 Terraform 建成本防護：月預算、預測告警、異常偵測、成本分攤標籤 | 新帳號踩到 2 個限制，都改成開關寫回程式碼 |

所有數字都來自 2026-12-03 的實測與當天抓的價格（ap-northeast-1，04:27 UTC）。
環境怎麼建見 [AWS-PLATFORM.zh-TW.md](AWS-PLATFORM.zh-TW.md)，效能數字怎麼來見 [AMD-EPYC-CPU-TUNING.zh-TW.md](AMD-EPYC-CPU-TUNING.zh-TW.md)。

---

## 0. 摘要

FinOps 要回答的不是「哪台機器便宜」，而是「**每一單位產出花多少錢**」。對 LLM 推論來說，單位就是 token。

這次用同一套環境量了三件事：

1. **CPU 調校**：同一台機器、同樣的錢，吞吐量從 150.65 提升到 213.05 tok/s，每百萬 token 從 US\$1.08 降到 US\$0.77。
2. **Spot**：推論節點改用 Spot，整個環境每小時從 US\$0.94 降到 US\$0.59（−38%）。
3. **使用率**：同樣的設定，機器只有 30% 的時間在忙，每百萬 token 就從 US\$0.77 變成 US\$2.55。

前兩項是工程上的優化，第三項是營運上的決定：**沒有流量時要不要關機、要不要縮容**。

---

## 1. 計算模型

```
環境每小時成本   = 推論節點 × 台數 + 固定開銷（k3s server、NGINX ×2，有 NLB 時再加 NLB）
每小時產出 token = tokens/s × 3600 × 使用率 × 推論節點台數
每百萬 token 成本 = 環境每小時成本 ÷ 每小時產出 token × 1,000,000
```

- **為什麼固定開銷也要算進去**：沒有 control plane 和入口，推論服務根本跑不起來。只算推論節點，會低估真正的單位成本。
- **使用率是什麼**：一小時裡機器在處理請求的比例。機器開著但沒流量時照樣計費，所以使用率越低，每個 token 分攤到的成本越高。
- 程式：`finops/cost_per_token.py`。價格不寫死在程式裡，由 `finops/fetch-prices.sh` 從 AWS 抓。

### 1.1 價格從哪來（`finops/fetch-prices.sh`）

![fetch-prices 輸出](img/aws/09-fetch-prices.png)

- **On-Demand**：AWS Pricing API（`aws pricing get-products`）。Pricing API 只在 us-east-1 等少數 region 提供，但查得到所有 region 的價格。
- **Spot**：`aws ec2 describe-spot-price-history`，取各可用區目前最便宜的價格。Spot 價格會變動，所以每次算成本前都要重抓。

ap-northeast-1，2026-12-03T04:27Z，USD/小時：

| 機型 | 用途 | On-Demand | Spot | Spot 折扣 |
|---|---|---|---|---|
| m7a.2xlarge | 推論節點（8 vCPU） | 0.59892 | 0.2447 | 59% |
| m7a.xlarge | k3s server | 0.29946 | 0.1057 | 65% |
| t4g.small | NGINX（ARM） | 0.0216 | 0.0075 | 65% |
| c7a.2xlarge | 推論節點候選（記憶體較少） | 0.5168 | 0.2005 | 61% |
| g6.xlarge | GPU 節點（之後比較用） | 1.1672 | 0.5915 | 49% |

---

## 2. 實測結果

### 2.1 三種 CPU 設定的每百萬 token 成本

`cost_per_token.py --spot-scope agents`：只有推論節點用 Spot，server 和 NGINX 用 On-Demand，這是 dev 環境的實際配置。使用率 100%。

| 設定 | tok/s | p95 (s) | 每小時（全 On-Demand） | 每 1M token（全 On-Demand） | 每小時（推論節點 Spot） | 每 1M token（推論節點 Spot） |
|---|---|---|---|---|---|---|
| ① 預設 auto | 150.65 | 7.048 | US\$0.94 | US\$1.74 | US\$0.59 | US\$1.08 |
| ② bind 0-5 | 179.79 | 5.805 | US\$0.94 | US\$1.45 | US\$0.59 | US\$0.91 |
| ③ CPU Manager static | 213.05 | 4.829 | US\$0.94 | US\$1.23 | US\$0.59 | **US\$0.77** |

- 三種設定的每小時成本一樣，因為機器一樣。差別全在**每小時產出多少 token**。這就是「效能優化等於降成本」最直接的證明。
- ③ 的 p95 也最低，所以這裡沒有「省錢但變慢」的取捨，兩邊同時變好。
- ① 的數字來自上午 c=1→8 壓測裡 c=8 那一段；② ③ 來自同樣連續 8 分鐘的壓測。

### 2.2 三個成本槓桿各有多大

都以 ③（213.05 tok/s）為基準：

| 槓桿 | 改變 | 每 1M token | 變化 |
|---|---|---|---|
| CPU 調校 | ① 預設 → ③ static | US\$1.08 → US\$0.77 | **−29%** |
| Spot（只有推論節點） | 全 On-Demand → 推論節點 Spot | US\$1.23 → US\$0.77 | **−37%** |
| Spot（全部節點） | 推論節點 Spot → 全部 Spot | US\$0.77 → US\$0.48 | −38% |
| 使用率 | 100% → 30% | US\$0.77 → US\$2.55 | **×3.3** |

**為什麼 dev 不把全部節點都改成 Spot**：

- k3s server 被 Spot 收回，整個叢集的 API 就停了。所以 Terraform 裡 server 預設 On-Demand（`server_use_spot = false`）。
- 推論節點被收回只是少一台 worker，而且設成 `persistent` + `stop`，收回後會用同一顆磁碟自動開回來。
- 多花的錢（US\$0.48 → US\$0.77）是在買控制平面的穩定。

**使用率才是最大的槓桿**：同樣的機器，使用率從 100% 掉到 30%，成本變 3.3 倍，比 CPU 調校和 Spot 加起來的效果還大。正式環境的對策是：

- 依流量自動縮容（HPA、Cluster Autoscaler、Karpenter），或排程在離峰時關機。
- 多個模型共用同一批節點，把使用率拉上去。

### 2.3 一個月會花多少

| 情境 | 每小時 | 一個月（730 小時） |
|---|---|---|
| dev 開著不關 | US\$0.587 | **約 US\$429** |
| 只在做實驗時開（每週約 10 小時） | US\$0.587 | 約 US\$25 |

我設的月預算是 US\$30。所以這個環境的使用方式是：**用 Terraform 隨時重建，用完就 `make aws-destroy`**。重建只要照順序跑幾個 make 指令（見 AWS-PLATFORM 的 §2.6），比讓它整個月開著便宜得多。

---

## 3. 成本防護：用 Terraform 建（`infra/aws/modules/finops`）

花錢的錯誤通常不是算錯，而是**忘記關**。所以防護要在第一次 apply 就一起建好。

| 防護 | 做法 | 為什麼 |
|---|---|---|
| 成本標籤 | provider 的 `default_tags` 讓所有資源自動帶 Project、Environment、Owner、CostCenter、ManagedBy | 帳單才能按專案拆開來看。沒有標籤的資源，在帳單上分不出是誰的 |
| 月預算 | `aws_budgets_budget`，只算 `Project = ai-inference-sre-lab` 的花費 | 同一個帳號以後有別的專案，也不會互相干擾 |
| 實際花費告警 | 達到預算的設定百分比時寄信 | 錢已經花了才通知，是最後一道防線 |
| **預測**告警 | AWS 預測當月會超過 100% 時寄信 | 月初就能發現「照這個速度會超支」，錢還沒花出去 |
| 異常偵測 | `aws_ce_anomaly_subscription`，每天檢查各服務的花費，異常超過門檻就寄信 | 抓預算抓不到的突發狀況，例如某個服務突然暴增 |
| 機型與架構選擇 | NGINX 用 ARM（t4g）、推論用 Spot、不建 NAT Gateway、S3 用 gateway endpoint | 在設計階段就把固定開銷壓低 |
| 備份儲存 | S3 lifecycle：dev 保留 30 天後自動刪除 | 備份不會無限累積 |

預算只算這個專案的寫法：

```hcl
resource "aws_budgets_budget" "monthly" {
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:Project$%s", var.project_tag_value)]   # 格式：user:<key>$<value>
  }

  notification {                     # 預測會超支就先警告
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = var.alert_emails
  }
}
```

### 3.1 新帳號踩到的兩個限制

| 限制 | 現象 | 修法 |
|---|---|---|
| 成本分攤標籤要先「出現在帳單上」 | 第一次 apply 時啟用標籤失敗：`Tag keys not found`（3 個） | 加 `activate_cost_allocation_tags` 開關，預設 false。資源跑過一天、標籤出現在帳單上之後，再改成 true 重新 apply |
| 每個帳號只能有一個 SERVICE 類型的異常偵測 monitor | 建立 monitor 失敗：超過上限。AWS 已經幫新帳號自動建了一個 | 加 `create_anomaly_monitor = false`，改用 `anomaly_monitor_arn` 把 email 訂閱掛到既有的那個 monitor |

查既有 monitor 的 ARN：

```bash
aws ce get-anomaly-monitors --query 'AnomalyMonitors[].MonitorArn' --output text
```

**學到**：成本工具很多是「帳號層級」的設定，不是每個專案各自一份。程式碼要能接受「已經存在的東西」，不能假設每樣都要自己建。

---

## 4. 沒有算進去的成本

上面的數字只算 EC2 執行個體的費用。實際帳單還會有：

- **公有 IPv4 位址**：每個 IP 按小時計費。這個環境有 4 台機器加上 server 的 Elastic IP。
- **EBS 磁碟**：server 60 GB、推論節點 80 GB，gp3。機器停了，磁碟還是照收。
- **資料傳輸**：從 Docker Hub、Hugging Face 下載映像和模型，以及對外回應的流量。
- **NLB**：新帳號還不能建（要開 Support case），所以這次沒有。開了之後要加上 NLB 每小時的固定費用和 LCU 用量費，用 `--lb-hourly` 參數帶入。
- **CloudWatch、S3 請求**。

要知道真正的總成本，以 Cost Explorer 依 `Project` 標籤分組為準。標籤啟用要等一天，下一次跑環境時補上這張表。

---

## 5. 怎麼重現

```bash
./finops/fetch-prices.sh                    # 抓即時價格 → finops/prices.json
python3 finops/cost_per_token.py bench/results/grafana-sustained.csv \
  --agent-type m7a.2xlarge --utilization 1.0 --slo-p95 6
python3 finops/cost_per_token.py bench/results/grafana-sustained.csv \
  --agent-type m7a.2xlarge --utilization 0.3 --slo-p95 6
python3 finops/cost_per_token.py bench/results/grafana-sustained.csv \
  --agent-type m7a.2xlarge --spot-scope all  # 假設全部節點都用 Spot
```

`--slo-p95` 會標出 p95 延遲超過門檻的設定：最便宜的設定如果延遲不合格，就不能選。這裡用 6 秒只是 lab 自訂的示範門檻，不是正式的 SLO。

---

## 6. 下一步

- [ ] 隔天開 `activate_cost_allocation_tags = true`，用 Cost Explorer 看實際帳單，補上第 4 節的總成本。
- [ ] GPU 配額核准後，用 g6.xlarge 跑同樣的壓測，比較 CPU 和 GPU 的每百萬 token 成本。g6.xlarge 的 Spot 價格（US\$0.59/h）跟現在整個 CPU 環境差不多，關鍵在 GPU 的吞吐量能高多少。
- [ ] 試 c7a.2xlarge：Spot 便宜 18%，記憶體比較少，看 0.5B 模型夠不夠用。

---

## 7. 一分鐘摘要（STAR）

> **S**：我在 AWS 上跑一套 LLM 推論的 lab，需要知道它真正的單位成本，也要避免忘記關機燒錢。
> **T**：用實際價格算出每百萬 token 的成本，找出最有效的降成本方法，並在第一天就建好成本防護。
> **A**：價格用 AWS Pricing API 和 Spot 價格歷史即時抓，不寫死。用壓測結果算出三種 CPU 設定的每百萬 token 成本，再分別比較 CPU 調校、Spot、使用率三個槓桿。用 Terraform 建了只算這個專案的月預算、預測告警和異常偵測；新帳號的兩個限制改成開關寫回程式碼。
> **R**：CPU 調校讓同一台機器的每百萬 token 從 US\$1.08 降到 US\$0.77（−29%），推論節點用 Spot 再省 37%。但影響最大的是使用率：只忙 30% 的時間，成本就變 3.3 倍。所以這個環境的策略是隨時重建、用完就刪，把一個月約 US\$429 壓到 US\$30 的預算內。
