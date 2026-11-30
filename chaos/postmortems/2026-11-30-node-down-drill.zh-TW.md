# Postmortem：唯一的 worker 節點故障，推論服務中斷約 16 分鐘（演練）

[English](2026-11-30-node-down-drill.en.md)

| | |
|---|---|
| 日期 | 2026-11-30 |
| 類型 | 故障演練（模擬 Spot VM 被回收：關閉 `k3s-agent-1`） |
| 服務中斷 | 約 16 分鐘（14:40:33 VM 關機 → 14:56:28 vLLM 恢復） |
| 偵測時間 | 約 2 分鐘（14:42:53 前 `NodeNotReady` 已觸發） |
| 嚴重度 | critical（演練環境，無實際使用者） |
| 撰寫人 | Rhosyn Wei |

## 摘要

關閉唯一的 worker 節點 `k3s-agent-1`。監控在演練前已移到 control plane（兼任 infra 節點），所以告警在約 2 分鐘內觸發。Kubernetes 約 5 分半後驅逐 vLLM，但新 pod 無處可去：唯一存活的節點是禁止業務負載的 control plane。服務一直中斷，直到節點開回來、模型重新載入。

演練共發現 **6 個問題**，其中 4 個是事前沒有預料到的：平台元件也只放在 worker、告警風暴、預設驅逐等待過長，以及**節點重開機後名稱改變，留下殘留的節點物件**。

## 時間軸

| 時間 | 事件 |
|------|------|
| 14:3x | **演練前檢查**：發現 Prometheus 與 Grafana 跑在要關閉的 worker 上，關機後監控會一起消失。先把監控固定到 control plane（infra 節點），再開始演練 |
| 14:39:36 | 演練開始，關閉 `k3s-agent-1` |
| 14:40:33 | VM 已關機 |
| 14:42:44 | `VLLMDown` 觸發（條件持續 2 分鐘） |
| 14:42:53 前 | `NodeNotReady` 觸發；同時出現約 20 個內建告警（告警風暴） |
| 約 14:46:00 | vLLM 被驅逐（等滿預設 300 秒），新 pod 建立後卡在 Pending |
| 14:47 | 根因確認：`0/2 nodes are available: 1 node(s) had untolerated taint {control-plane}, 1 node(s) had untolerated taint {unreachable}` |
| 約 14:51 | `PodPendingTooLong` 觸發，共 2 個：vLLM 與 `cert-manager-cainjector`（14:52:24 確認） |
| 14:53:23 | 依 runbook 修復：重新啟動 `k3s-agent-1` |
| 14:53:31 | VM 已啟動 |
| 14:56:28 | 節點 Ready，vLLM `1/1 Running`（模型重新載入約 3 分鐘） |
| 14:56:32 | 驗證：API 回 200，服務恢復 |
| 14:58 | `NodeNotReady` 仍未解除。發現節點重開機後名稱改變（FQDN → 短名稱），叢集裡多出一個節點，舊的節點物件殘留為 NotReady |
| 14:59:23 | 刪除殘留節點物件，卡在 Terminating 的 pod 清除 |
| 約 15:00 | 所有告警解除 |

## 影響

- vLLM 推論服務**完全中斷約 16 分鐘**。
- `cert-manager-cainjector` 同樣中斷。若長時間未恢復，KServe webhook 的憑證將無法注入（見技術文件坑 4、坑 5）。

## 根因

**直接原因**：只有一個 worker 節點，vLLM 只有 1 個副本。control plane 依設計加了 taint、不接受業務負載（坑 10 的修正）。所以 worker 一掛，就沒有任何節點能接手。

**造成中斷時間拉長的因素**：

| 階段 | 時間 | 原因 |
|------|------|------|
| 等待驅逐 | 約 5 分半 | 預設 `tolerationSeconds: 300`，節點失聯後 pod 要等 5 分鐘才會被驅逐 |
| 無處可排 | 約 7 分鐘 | 沒有第二個 worker |
| 冷啟動 | 約 3 分鐘 | 節點回來後，vLLM 要重新下載 image、載入與編譯模型 |

## 偵測

- 自訂的 `VLLMDown`（2 分鐘）與 `NodeNotReady`（1 分鐘）在約 2 分鐘內觸發。
- 內建規則反應較慢：`TargetDown` 要 10 分鐘、`KubeletInstanceUnreachable` 要 15 分鐘。這證明了針對自己的服務撰寫專屬告警的必要性。
- **告警風暴**：一個根因（一台機器關機）同時觸發約 20 個告警，包括 `TargetDown` × 3、`KubePodNotReady` × 7、`KubeDeploymentReplicasMismatch` × 3、`KubeDaemonSetMisScheduled` × 2 等。值班者很難一眼看出根因。

## 做得好的地方

- **演練前先檢查監控放在哪裡**：發現 Prometheus 與要關閉的節點在同一台，先移到 infra 節點。否則這次演練不會有任何告警。
- 告警標籤、runbook 和 `kubectl get events` 讓根因在 1 分鐘內確認。
- 依 runbook 選擇「把節點開回來」，而不是「拿掉 control plane 的 taint」。後者雖然能讓 vLLM 立刻跑起來，但會讓推論負載拖垮叢集管理。

## 可以更好的地方

1. **沒有備援**：單一 worker、單一副本，任何一台機器故障就是全面中斷。
2. **平台元件也是單點**：cert-manager 只在 worker 上，事前只想到監控，沒想到其他平台元件。
3. **驅逐等待太久**：預設 300 秒對推論服務來說太長。
4. **告警風暴**：沒有 Alertmanager 的抑制（inhibition）與分組設定。
5. **節點名稱不固定**：k3s 用機器的 hostname 當節點名稱。重開機後 hostname 從 FQDN 變成短名稱，產生一個新的節點物件，舊的殘留為 NotReady，讓告警無法解除、綁在舊節點的 pod 卡在 Terminating。如果是 StatefulSet（例如資料庫），新 pod 會被擋住無法啟動。
6. **對外 IP 會改變**：VM 重開後對外 IP 從 34.81.154.216 變成 35.194.207.121，Ansible inventory 與 SSH 設定隨之失效。

## 後續行動

| # | 行動 | 解決 | 狀態 |
|---|------|------|------|
| 1 | Ansible 安裝 k3s 時以 `--node-name` 固定節點名稱 | 問題 5 | 待辦 |
| 2 | runbook 加入「檢查並刪除殘留節點物件」步驟 | 問題 5 | ✅ 已完成 |
| 3 | vLLM 設定 `tolerationSeconds: 30`（`not-ready` 與 `unreachable`） | 問題 3 | 待辦 |
| 4 | Alertmanager inhibition：`NodeNotReady` 觸發時抑制同節點的 pod 與 target 告警，並依節點分組 | 問題 4 | 待辦 |
| 5 | cert-manager、KServe controller 等平台元件固定到 infra 節點 | 問題 2 | 待辦 |
| 6 | 正式環境：至少 2 個 worker、vLLM 2 個副本、PodDisruptionBudget、topologySpreadConstraints | 問題 1 | 設計建議 |
| 7 | 模型快取到節點或 PVC，縮短冷啟動 | 冷啟動 | 待辦 |
| 8 | 使用固定對外 IP，或改用 gcloud 動態 inventory | 問題 6 | 待辦 |

## 證據

- `docs/img/12-vllm-evicted-pending.png`：舊 pod Terminating、新 pod Pending
- `docs/img/13-alerts-node-down.png`：`NodeNotReady` 觸發
- `docs/img/13b-alert-storm.png`：告警風暴
- `docs/img/14-vllm-pending.png`：`FailedScheduling` 原因
- `docs/img/14b-alert-pending-too-long.png`：`PodPendingTooLong`（vLLM 與 cert-manager）
- `docs/img/15-vllm-recovery.png`：Pending → ContainerCreating → Running
- `docs/img/15a-stale-node.png`：重開機後出現三個節點
- `docs/img/15b-alerts-all-green.png`：告警全部解除
- `chaos/postmortems/node-down-timeline.txt`：演練時即時記錄的時間
