# Ansible：--node-name 修正與面試練習

## 1. 這次改了什麼

`site.yml` 和 `upgrade.yml` 安裝 k3s 時加上 `--node-name {{ inventory_hostname }}`。

**為什麼**：k3s 預設用 VM 的 hostname 當節點名稱。GCP 上 hostname 剛好等於 VM 名稱，所以以前沒出事；但：
- VM 重建後如果 hostname 變了，會以**新節點**加入，舊節點永遠 NotReady（節點故障演練的事後檢討就是這個問題）。
- 搬到 AWS 後，EC2 的 hostname 是 `ip-10-0-1-23` 這種格式，跟 inventory 對不上。`upgrade.yml` 的 `kubectl drain {{ inventory_hostname }}` 和 `gpu-node.yml` 的 label 都會找不到節點。

加了這個參數，節點名稱永遠等於 inventory 裡的名字，playbook 和叢集才對得起來。

**注意**：安裝 task 用了 `creates: /usr/local/bin/k3s`，已經裝過 k3s 的節點會跳過。現有叢集要套用新參數，要跑 `make upgrade`（它不檢查 `creates`，會重跑安裝程式）。

## 2. 自己動手練（約 1 小時）

先不要看答案，自己做：

1. 在 `group_vars/all.yml` 加一個變數 `k3s_extra_args: ""`，讓 server 和 agent 的安裝指令都帶上它。用 `--check --diff` 跑看看會改什麼。
2. 把 `Disable swap` 改成冪等（idempotent）：只有 `swapon --show` 有輸出時才執行，並讓 `changed` 正確反映有沒有改。
3. 寫一個 handler：`/etc/rancher/k3s/config.yaml` 有變更時才重啟 k3s。
4. 用 `ansible-playbook --syntax-check` 和 `ansible-lint` 檢查。

## 3. 面試常問，練到能用自己的話講

| 問題 | 重點 |
| --- | --- |
| 什麼是冪等？這個 repo 哪裡有做、哪裡沒做？ | `creates:`、`changed_when`；`command`／`shell` 預設不冪等 |
| `serial: 1` 在 `upgrade.yml` 做什麼？ | 一次只升級一台，失敗就停，避免整個叢集一起掛 |
| `delegate_to` 用在哪？ | drain 要在 server 上跑 kubectl，但迴圈跑的是 agent |
| agent 怎麼拿到 server 的 token？ | `slurp` 讀檔 → `set_fact` → `hostvars[groups['server'][0]].k3s_token` |
| `shell` 和 `command` 差在哪？ | `shell` 經過 /bin/sh，可用管線和變數展開；`command` 比較安全 |
| 怎麼在不改機器的情況下預覽變更？ | `--check --diff` |
| 機密怎麼處理？ | 這個 repo：Vault；Ansible 本身：`ansible-vault`、`no_log: true` |

## 4. 驗證紀錄（實際跑過後填）

- [ ] AWS 上 `make cluster` 後 `kubectl get nodes` 的節點名稱是 k3s-server、k3s-agent-1（不是 ip-10-…）
- [ ] 練習 1～4 完成，commit：
