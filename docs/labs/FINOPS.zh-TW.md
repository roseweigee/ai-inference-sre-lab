# FinOps：推論成本分析

> 狀態：成本計算腳本、價格抓取腳本、Terraform 預算告警已完成；**真實數字要等 AWS 上跑完 benchmark 才有**。不要用範例數字寫進履歷。

## 1. 要回答的問題

1. 每產生 **100 萬個 token** 要花多少錢？On-Demand 和 Spot 各是多少？
2. 哪個 CPU 設定（`bench/experiments.sh` 的 pinning 實驗）**每塊錢產生最多 token**，而且 p95 延遲還在 SLO 內？
3. 使用率對成本的影響有多大？
4. 怎麼防止忘記關機燒錢？

## 2. 計算方式（`finops/cost_per_token.py`）

```
叢集每小時成本 = 推論 agent × 台數 + 固定開銷（server、NGINX ×2、NLB）
每小時 token 數 = tokens/s × 3600 × 使用率 × agent 台數
每百萬 token 成本 = 叢集每小時成本 ÷ 每小時 token 數 × 1,000,000
```

**重點：使用率影響最大。** 機器只有 20% 時間在忙，每個 token 的成本就是滿載時的 5 倍。所以 FinOps 不只是「選便宜的機器」，還有「讓機器忙起來或關掉」。

## 3. 怎麼跑

```bash
./finops/fetch-prices.sh                       # 用 AWS Pricing API 和 Spot 歷史價格抓「現在」的價格
make experiments                               # 在 AWS 上跑 pinning 實驗 → bench/results/experiments.csv
python3 finops/cost_per_token.py bench/results/experiments.csv \
  --agent-type m7a.2xlarge --utilization 1.0 --slo-p95 5 --lb-hourly <查 NLB 價格> --out finops/report-full.csv
python3 finops/cost_per_token.py bench/results/experiments.csv \
  --agent-type m7a.2xlarge --utilization 0.2 --slo-p95 5 --lb-hourly <同上> --out finops/report-20pct.csv
```

想比較機型：把 `agent_instance_type` 改成 `c7a.2xlarge`（記憶體較少、較便宜）再跑一次 benchmark。

## 4. 已經做好的防護（`infra/aws/modules/finops`）

| 防護 | 內容 |
| --- | --- |
| 預算 | 每月 US$50（dev），實際花費達 50%／80%／100% 和**預測**超過 100% 時寄信 |
| 成本標籤 | 所有資源自動帶 Project、Environment、Owner、CostCenter；啟用為成本分配標籤，Cost Explorer 可以依專案分組 |
| 異常偵測 | 每天檢查各服務花費，異常超過 US$10 就通知 |
| 儲存分層 | 備份 30 天轉 Standard-IA、90 天轉 Glacier IR，dev 30 天刪除 |
| 機型選擇 | NGINX 用 ARM（Graviton）便宜；推論用 Spot |
| 不用 NAT Gateway | lab 省下固定月費（見 AWS-TERRAFORM 的取捨） |

## 5. 報告範本（實際數字填入後，可以放進技術文件或面試簡報）

| 設定 | tokens/s | p95 (s) | On-Demand $/1M tokens | Spot $/1M tokens | 符合 SLO |
| --- | --- | --- | --- | --- | --- |
| ＿ | ＿ | ＿ | ＿ | ＿ | ＿ |

結論（填寫範例架構）：「在 ＿ 設定下，Spot 比 On-Demand 便宜 ＿%；使用率從 100% 降到 20%，每百萬 token 成本從 ＿ 變成 ＿。建議 ＿。」

- [ ] 價格抓取日期：
- [ ] 實際一個月的 AWS 帳單（Cost Explorer 依 Project 標籤）：
