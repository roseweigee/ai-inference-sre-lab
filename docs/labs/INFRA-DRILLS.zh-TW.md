# 基礎設施故障演練：TLS、DNS、時鐘偏移

> 狀態：腳本與 runbook 已完成；**演練結果與事後檢討待實際跑過後填寫**（第 4 節）。

這三種故障是 SRE 和雲端整合面試最常現場考的：「憑證過期你怎麼查？」「Pod 連不到外面，怎麼判斷是不是 DNS？」「為什麼某台機器上的 JWT 一直驗證失敗？」做過一次並寫下紀錄，面試就能講具體過程，而不是背理論。

## 1. 三個演練

| 演練 | 怎麼弄壞 | 用什麼工具查 | Runbook |
| --- | --- | --- | --- |
| TLS | 換上昨天就過期的憑證；換上主機名稱不對的憑證 | `openssl s_client`、`openssl x509 -dates -ext subjectAltName` | `chaos/runbooks/RUNBOOK-TLS.md` |
| DNS | ① CoreDNS 縮到 0（全叢集）② llm 命名空間的 egress NetworkPolicy 忘了開 53 port（只壞一個命名空間） | `dig`、`/etc/resolv.conf`、`kubectl get endpoints kube-dns`、`tcpdump` | `chaos/runbooks/RUNBOOK-DNS.md` |
| 時鐘偏移 | 停掉 agent 的 chrony，時間調快 10 分鐘或 400 天 | `timedatectl`、`chronyc tracking`、k3s-agent 日誌的 x509 錯誤、JWT 驗證 Pod | `chaos/runbooks/RUNBOOK-CLOCK-SKEW.md` |

## 2. 怎麼跑

```bash
# TLS（約 30 分鐘）
./chaos/infra/tls-drill.sh setup              # client 每 5 秒打一次，應該都是 OK
kubectl -n drill logs -f deploy/tls-client     # 另一個終端機一直開著
./chaos/infra/tls-drill.sh expired            # → 照 RUNBOOK-TLS 查，再 restore
./chaos/infra/tls-drill.sh wrong-san          # → 同上
./chaos/infra/tls-drill.sh restore && ./chaos/infra/tls-drill.sh cleanup

# DNS（約 30 分鐘）
./chaos/infra/dns-drill.sh debug-pod && ./chaos/infra/dns-drill.sh check
./chaos/infra/dns-drill.sh coredns  → check → 查 → restore
./chaos/infra/dns-drill.sh netpol   → check → 查 → restore
# 重點：分辨 NXDOMAIN（伺服器回答「沒有這個名字」）和 timeout（根本沒回答）

# 時鐘偏移（約 40 分鐘）
./chaos/infra/clock-drill.sh status
./chaos/infra/clock-drill.sh skew 10min && ./chaos/infra/clock-drill.sh jwt   # JWT 被拒，節點還是 Ready
./chaos/infra/clock-drill.sh restore
./chaos/infra/clock-drill.sh skew 400days     # 約 1 分鐘內節點 NotReady，看 k3s-agent 日誌
./chaos/infra/clock-drill.sh restore
```

時鐘演練用 Ansible ad-hoc 指令操作節點，所以 `ansible/inventory/hosts.ini` 要先設定好。JWT 是在**你的筆電**上用 openssl 簽的（時間正確），再丟到時間被調快的節點上驗證，所以能看到「同一個 token，在不同機器上結果不同」。

leeway 的實驗：Spring Security 預設容忍 60 秒的時鐘差。偏移 10 分鐘時，leeway 0 和 60 都會拒絕，說明 leeway 只能吸收小誤差，真正的解法是修好時間同步。

## 3. 面試時怎麼講（範例架構，用你自己的實測數字取代）

> 「我在 lab 上做過時鐘偏移演練。把一台 worker 的 chrony 停掉、時間調快 10 分鐘，那台機器上的 Pod 驗證 JWT 就失敗，其他節點正常。調快 400 天，k3s 憑證看起來過期，kubelet 連不上 API server，大約＿＿秒後節點 NotReady。排查時先比對所有節點的時間，再看 k3s-agent 日誌的 x509 錯誤。修復是重新啟用 chrony、用 chronyc makestep 立刻校正，再重啟 agent。預防是用 node_exporter 的 node_timex_offset_seconds 設告警。」

## 4. 演練紀錄（實際跑過後填）

每個演練用 `chaos/postmortems/TEMPLATE.md` 寫一份事後檢討，時間軸從 `chaos/postmortems/*-timeline.txt` 複製。

- [ ] TLS 過期：client 錯誤訊息＿＿；從開始到找到原因＿＿分鐘
- [ ] TLS 主機名稱錯誤：錯誤訊息＿＿
- [ ] DNS CoreDNS 掛掉：dig 結果（timeout 還是 NXDOMAIN）＿＿
- [ ] DNS NetworkPolicy：怎麼確定是政策擋掉（tcpdump 結果）＿＿
- [ ] 時鐘 10 分鐘：JWT 結果截圖＿＿
- [ ] 時鐘 400 天：節點幾秒後 NotReady＿＿；日誌中的 x509 錯誤＿＿；restore 後幾秒恢復＿＿
