# NGINX 入口層與高可用

> 狀態：Terraform（NLB + 2 台 NGINX）、Ansible playbook、故障切換演練腳本已完成；**演練數字待實測**。

## 1. 流量路徑

用戶端 → **NLB**（2 個 AZ、TCP 直通）→ **NGINX ×2**（TLS 終止、限流、重試）→ k3s **NodePort 30080** → vLLM

## 2. NGINX 做了什麼（`ansible/templates/nginx-vllm.conf.j2`）

| 功能 | 設定 | 為什麼 |
| --- | --- | --- |
| TLS 終止 | `listen 443 ssl http2`，TLS 1.2/1.3 | NLB 只轉 TCP，憑證放在 NGINX |
| 健康檢查端點 | port 80 `/healthz` 回 200 | NLB 每 10 秒檢查，連續 2 次失敗（約 20 秒）就移出 |
| 限流 | 每個 IP 10 req/s，burst 20，超過回 429 | CPU 推論很貴，一個用戶端就能拖垮整台 |
| 被動健康檢查 | `max_fails=3 fail_timeout=10s` | 後端掛掉時，NGINX 暫停送流量給它 |
| 重試 | `proxy_next_upstream error timeout http_502 http_503`，最多 2 次 | 一台 agent 出問題時自動換另一台 |
| 串流 | `proxy_buffering off`、`proxy_read_timeout 300s` | token 產生後立刻送出；長回答不會被切斷 |
| 長連線 | `keepalive 16` + `Connection ""` | 不用每個請求都重新建 TCP 連線 |
| 計時日誌 | `rt=` `urt=` | 分辨慢在 NGINX 還是慢在 vLLM |

NLB 設定重點：`deregistration_delay = 15`（預設 300 秒會讓切換很慢）、跨 AZ 負載平衡開啟。

## 3. 演練：關掉一台 NGINX

```bash
export VLLM_API_KEY=...
./chaos/infra/nginx-failover.sh probe          # 終端機 1：每秒打一次，記錄狀態碼和延遲
./chaos/infra/nginx-failover.sh stop nginx-1   # 終端機 2
# 觀察：多少秒內出現失敗？NLB 多久把 nginx-1 移出？
./chaos/infra/nginx-failover.sh start nginx-1
```

另外可以試：
- 用 `hey` 或迴圈 curl 每秒打 50 次，確認收到 429（限流生效）。
- 把 vLLM 縮到 0，看 NGINX 回 502 還是 504，用 `urt=` 判斷。

## 4. 實測紀錄（實際跑過後填）

- [ ] 停掉 nginx-1 後，用戶端看到失敗的秒數：＿（預期：最多約 20 秒內部分請求失敗）
- [ ] NLB target 變成 unhealthy 的時間：＿
- [ ] 恢復後重新 healthy 的時間：＿
- [ ] 限流觸發截圖（429）：
- [ ] 改進想法（例如縮短健康檢查間隔的代價）：
