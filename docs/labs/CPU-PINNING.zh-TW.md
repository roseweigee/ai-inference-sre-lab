# CPU pinning：從容器內的執行緒綁定，到 Kubernetes 的獨占核心

> 狀態：Ansible playbook、干擾負載（noisy neighbor）實驗腳本已完成；**實驗數字待實測**。

## 1. 兩層 pinning

| 層級 | 誰決定 CPU | 這個 repo 的實驗 |
| --- | --- | --- |
| 容器內 | vLLM 的 OpenMP 執行緒綁到哪幾顆核心（`VLLM_CPU_OMP_THREADS_BIND`） | `bench/experiments.sh`（已有） |
| 容器之間 | kubelet 的 **CPU Manager**：`static` 政策下，Guaranteed Pod 且 CPU 是整數時，拿到**獨占核心**，其他 Pod 不能用 | `bench/experiments-cpumanager.sh`（新增） |

預設的 `none` 政策：所有 Pod 共用所有核心，只靠 CFS quota 限制「用多少時間」，不限制「用哪幾顆」。所以隔壁 Pod 一忙，vLLM 的執行緒會被搶走、在核心之間搬來搬去，快取也被洗掉。

## 2. 實驗設計

| 組別 | CPU Manager | vLLM QoS | 干擾負載 | 要看什麼 |
| --- | --- | --- | --- | --- |
| A | none | Burstable（requests 4／limits 6） | 無 | 基準線 |
| B | none | Burstable | stress-ng 6 個 worker | 共用核心時，被拖慢多少 |
| C | static | Guaranteed（6 = requests = limits） | stress-ng 6 個 worker | 獨占核心能不能擋住干擾 |

預期（要用實測驗證，不一定成立）：B 的 tokens/s 下降、p95 上升；C 接近 A。

`reserved-cpus=0`：CPU 0 留給作業系統和 k3s，不會被分出去獨占。

**AWS 和 GCP 的差異**：GCP C3D 的 vCPU 是超執行緒（SMT），兩個 vCPU 共用一顆實體核心；AWS m7a 的每個 vCPU 都是實體核心。所以同樣「6 顆 CPU」，在 m7a 上是 6 顆實體核心，在 C3D 上可能只有 3 顆。比較兩邊結果時要考慮這點。

## 3. 怎麼跑

```bash
export VLLM_API_KEY=... ; source .venv/bin/activate
make experiments-cpumanager        # 自動切政策（會 drain 節點）、改 vLLM 資源、開關干擾負載、壓測
# 結果：bench/results/cpumanager.csv
```

腳本會印出 vLLM 容器的 QoS 等級和 `Cpus_allowed_list`：A／B 應該是所有核心（例如 0-7），C 應該是獨占的 6 顆（例如 1-6）。這是「真的有獨占」的證據，記得截圖。

搭配 perf：在 B 和 C 各跑一次 `make profile`，比較 context switch 和 CPU migration 次數（`bench/perf/perf-stat.sh` 有記錄）。

## 4. 實測紀錄（實際跑過後填）

| 組別 | Cpus_allowed_list | tokens/s (c=8) | p95 (s) | context switches | cpu-migrations |
| --- | --- | --- | --- | --- | --- |
| A | ＿ | ＿ | ＿ | ＿ | ＿ |
| B | ＿ | ＿ | ＿ | ＿ | ＿ |
| C | ＿ | ＿ | ＿ | ＿ | ＿ |

結論：
