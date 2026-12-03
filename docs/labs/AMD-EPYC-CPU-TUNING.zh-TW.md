# AMD EPYC 上的 CPU 調校：LLM 推論 +18.5%、PostgreSQL +10.2%

**AMD EPYC Genoa (m7a) · vLLM CPU 後端 · PostgreSQL · Kubernetes CPU Manager · cgroup CFS · perf / flame graph · 成本/每百萬 token**

| 做了什麼 | 結果 |
|---|---|
| 在 AMD EPYC 9R14（AWS m7a.2xlarge）上跑 vLLM CPU 推論，發現 CPU throttling 約 90% | 追到根因：執行緒數與 CPU 配額不對齊 |
| 應用層修正 → kubelet 層修正（CPU Manager static + Guaranteed QoS） | 同樣連續壓測 8 分鐘：throttling 98.5% → **35.7%**，吞吐量 179.79 → **213.05 tok/s（+18.5%）**，p50 5.68 → 4.80 秒（−15%） |
| 換算成本 | 每百萬 token US\$0.91 → **US\$0.77**（−15%），比 GCP C3D 上的同一套服務快 18% |
| perf + flame graph 分析剩下的 36% throttling，再用實驗驗證 | 來源是 OpenMP 空轉；把它關掉 throttling 歸零但吞吐量 **−12%**，所以保留 vLLM 預設 |
| 同一套方法用在 PostgreSQL（pgbench，配額 4 顆） | 連線數用滿配額時 throttling 97% → **26%**，吞吐量 89,571 → **98,723 tps（+10.2%）** |

所有數字都來自 2026-12-03 當天的實測輸出。
測試環境怎麼建的（Terraform + Ansible）見 [用 Terraform + Ansible 在 AWS 建置 LLM 推論平台](AWS-PLATFORM.zh-TW.md)。

相關文件：
- CPU pinning 理論：[CPU-PINNING.zh-TW.md](CPU-PINNING.zh-TW.md)
- 成本實測（Spot、使用率、成本防護）：[FINOPS.zh-TW.md](FINOPS.zh-TW.md)

---

## 0. 摘要

vLLM 在 CPU 上做推論時，用 OpenMP 開多條執行緒平行計算。Kubernetes 用 cgroup 的 CFS quota 限制 container 的 CPU。這兩者沒對齊時，container 每 100 ms 都會用完配額、被暫停，平行計算整批卡住。

1. **發現**：c=8 壓測時 Grafana 顯示 throttling 約 90%。vLLM 自動開了 7 條執行緒，但 limit 只有 6。
2. **應用層修正**：手動綁 6 條，吞吐量 150.65 → 179.01 tok/s。但改進量測方法後發現 throttling 仍有 79–98.5%，治標不治本。
3. **kubelet 層修正**：開 CPU Manager static policy + Guaranteed QoS，pod 拿到 6 顆獨佔核。vLLM 看到正確的 CPU 數量，自己切成「5 條推論執行緒 + 1 顆給 API server」。throttling 降到 **28–36%**（短測 28%，持續 8 分鐘 36%），連續壓測 8 分鐘的吞吐量 **213.05 tok/s**，比同樣條件下的應用層修正（179.79）高 **18.5%**。
4. **Profiling（perf + flame graph）**：修正後 vLLM pod 用了 5.97 顆 CPU，仍頂在配額 6；其中約 24% 花在 OpenMP 執行緒空轉（整台 11.5%）和 `sched_yield` 忙等（6.9%），而不是計算。`KMP_BLOCKTIME` 實驗證實這是剩下 35.7% throttling 的主要來源：關掉空轉後 throttling 降到 0，但吞吐量反而少 12%，所以這 36% 不是瓶頸（§5.6）。
5. **同一套方法用在 PostgreSQL**：配額同樣 4 顆，連線數多到用滿配額時（32 clients），Burstable 的 throttling 97%，改用 CPU Manager 獨佔核後降到 26%，吞吐量 **+10.2%**（89,571 → 98,723 tps），每筆交易的 CPU 時間 45.0 → 40.5 µs（§6）。

---

## 1. 測試環境

| 項目 | 值 |
|---|---|
| 推論節點 | AWS m7a.2xlarge（Spot），ap-northeast-1 |
| CPU | **AMD EPYC 9R14**（AWS 客製 Genoa，第 4 代 EPYC），8 vCPU |
| 拓撲 | 1 socket、1 NUMA node、**1 個 CCX**（8 核共用 32 MiB L3）、**不開 SMT**（1 vCPU = 1 實體核） |
| Kubernetes | k3s v1.30.6，kernel 7.0.0-1018-aws |
| 推論服務 | vLLM v0.24.0（CPU 後端），經 KServe RawDeployment 部署 |
| 模型 | Qwen/Qwen2.5-0.5B-Instruct，max_model_len 2048 |
| 預設資源 | requests 4 CPU / limits 6 CPU（Burstable） |

### 1.1 拓撲（`make cpu-topology`，14:36 實測）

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

---

## 2. 量測方法

上午用筆電經 port-forward 壓測，下午發現幾個會讓數字失真的問題，`bench/lib.sh` 都改掉了：

| 問題 | 改法 |
|---|---|
| 筆電網路（手機熱點）不穩，port-forward 會 timeout，延遲數字被網路污染 | 壓測工具改成在 k3s-server 上跑的 Kubernetes Job，直接打叢集內的 Service |
| pod 重啟後前幾個請求很慢（編譯、cache 是空的） | 每個案例先跑 16 個請求暖機，結果丟掉 |
| 手動取 `cpu.stat` 時混入閒置時間，throttling 被低估 | 只在壓測開始前、結束後各取一次，算差值 |
| 不知道設定有沒有真的生效 | 每個案例記錄 QoS、`Cpus_allowed_list`、vLLM 實際綁的核、throttled 比例 |

### 2.1 throttling 怎麼算

```
throttled 比例 = Δnr_throttled / Δnr_periods      （cgroup cpu.stat，壓測前後差值）
```

CFS 把時間切成 100 ms 的週期。`nr_periods` 是經過了幾個週期，`nr_throttled` 是其中幾個週期因為用完配額被暫停。

### 2.2 看 Grafana 要注意的兩件事

1. **儀表板是用 pod 名稱篩選的**。pod 重建後名稱會變（例如 `...-78449c779f-5mzq6` 變成 `...-57bc6784b6-hz78l`），要在上方的 pod 下拉選單切到新的 pod，才看得到新資料。
2. **rate 視窗會把短的壓測抹平**。一輪 c=8、40 個請求只跑三十幾秒，`rate(...[5m])` 會把它跟前後的閒置時間平均在一起，所以圖上的峰值會比實際低。
   - 圖適合看趨勢、做前後對比（§3.4）。要精確的數字，改用 **cgroup `cpu.stat` 的前後差值**。

---

## 3. 第一階段：發現問題與應用層修正

### 3.1 基準：預設設定（auto 綁核）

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

### 3.2 發現 throttling

壓測期間 Grafana 的 CPU Throttling 面板：

![throttling 約 90%](img/aws/12-grafana-throttling-before.png)

- CPU Usage 爬到接近 6（剛好是 limit），**throttling 維持在 90% 以上**。
- 這裡的 throttling = `nr_throttled / nr_periods`。在 CFS 的每個 100 ms 週期裡，有 9 成的週期 container 把配額用完、被暫停到下個週期。

### 3.3 追根因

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

### 3.4 應用層修正：綁 6 條執行緒

| 測試 | 並發 | tok/s | p50 (s) | p95 (s) | 跟 auto 比 |
|---|---|---|---|---|---|
| auto（修正前） | 8 | 150.65 | 6.754 | 7.048 | — |
| bind 0-5，重啟後第一次 | 8 | 165.16 | 5.854 | 7.398 | +9.6% |
| bind 0-5，第二次 | 8 | **179.01** | **5.690** | **5.967** | **+18.8%** |

![bind 0-5 第一次](img/aws/15-bench-bind-0-5.png)
![bind 0-5 第二次](img/aws/18-bench-bind-0-5-rerun.png)

**先說明三種設定是什麼**

| 設定 | 是什麼 | 在這次實驗裡的意思 |
|---|---|---|
| **① auto** | vLLM 自己決定要開幾條 OpenMP 推論執行緒、綁在哪幾顆核上（環境變數 `VLLM_CPU_OMP_THREADS_BIND=auto`） | 預設值。vLLM 看到整台機器有 8 顆核，就開了 7 條執行緒，留 1 顆給自己的 API server。但 container 只被允許用 6 顆核的 CPU 時間，所以配額不夠用 |
| **② bind 0-5** | 手動指定只用 0 到 5 號核，也就是 6 條執行緒（`VLLM_CPU_OMP_THREADS_BIND=0-5`） | 上午的「應用層修正」：讓執行緒數等於 CPU limit。pod 的 QoS 還是 **Burstable**，CPU 和其他 pod 共用 |
| **③ static + Guaranteed** | Kubernetes 的兩個設定一起用：kubelet 的 **CPU Manager static policy**，加上 pod 的 **Guaranteed QoS** | 下午的「kubelet 層修正」：kubelet 直接把 1 到 6 號核獨佔給這個 pod，其他 pod 不能用。vLLM 只看得到這 6 顆，自己算出「5 條推論執行緒 + 1 顆給 API server」 |

幾個相關名詞：

- **CPU limit 與 CFS quota**：`limits.cpu: 6` 的意思不是「只能用 6 顆核」，而是「每 100 毫秒最多用 600 毫秒的 CPU 時間」。Linux 的 CFS 排程器負責算這個配額，用完了就把整個 container 暫停到下一個 100 毫秒，這就叫 **throttling**。
- **QoS 等級**：Kubernetes 依 requests 和 limits 把 pod 分成三級。**Guaranteed**：每個容器的 requests 等於 limits。**Burstable**：有設 requests 但跟 limits 不同，這次是 requests 4、limits 6。BestEffort：完全沒設。
- **CPU Manager static policy**：kubelet 預設（none）讓所有 pod 共用全部的核，只用 CFS 配額限制總量。改成 static 之後，**Guaranteed 而且 CPU 是整數**的 pod 會拿到專屬的核（cpuset），不再跟別人共用。CPU 0 被設成 `reserved-cpus`，留給系統和 k3s。
- **cpuset / `Cpus_allowed_list`**：一個程序被允許在哪幾顆核上執行。① 和 ② 是 `0-7`（看得到整台），③ 是 `1-6`（只看得到自己的 6 顆）。

**Grafana：三種設定的持續壓測對比**（同一個面板、同樣的 15 分鐘視窗）

![三種設定的 Grafana 對比](img/aws/24-grafana-three-configs.png)

| | ① auto（上午） | ② bind 0-5 | ③ static + Guaranteed |
|---|---|---|---|
| OMP 執行緒 / CPU limit | 7 / 6 | 6 / 6 | 5（+1 顆給 API server）/ 6 |
| 壓測長度 | c=1→8 連跑約 10 分鐘 | c=8 連續 8 分鐘（640 個請求） | c=8 連續 8 分鐘（800 個請求） |
| 吞吐量（tok/s） | 150.65（c=8 那段） | 179.79 | **213.05** |
| p50 / p95（秒） | 6.754 / 7.048 | 5.681 / 5.805 | **4.802 / 4.829** |
| CPU Usage（圖上） | 貼著 limit 6 | 貼著 limit 6 | 5.99（requests = limits = 6） |
| CPU Throttling（圖上） | 90% 以上 | **接近 100%** | **約 37%** |
| throttled（`cpu.stat`，負載期間） | 未量測 | **98.5%** | **35.7%** |

讀圖的重點：

- ② 修正了上午的結論：綁成 6 條後吞吐量確實提升（179.79 tok/s），但**在持續負載下幾乎每個週期都還是被 throttle**。API server、tokenizer 這些程序也在同一個 container 裡，和 6 條 OMP 執行緒一起搶 6 核的配額。
- ③ 的 CPU 用量同樣貼近 6 核，但 throttling 只剩約 37%：工作量一樣滿，卻很少被暫停。
- 上午修正後曾截到一張 throttling「只有 25%」的圖，那是壓測只跑了半分鐘、被 Grafana 的 5 分鐘 rate 視窗稀釋的假象，已經用 ② 取代。**這也是為什麼壓測要跑得比監控的平均視窗長。**

**為什麼第一次比較慢**：重啟後的暖機效應。

- PyTorch inductor 會對還沒編譯過的形狀做編譯，prefix cache 是空的，記憶體配置也還沒穩定。
- 第一次 p95 7.398 s 甚至比修正前還高，就是被前幾個冷請求拉高的。
- 所以 `bench/lib.sh` 現在每次量測前都先跑 16 個請求暖機，結果丟掉不算。

**修正後還有沒有 throttling**：有，而且比當時以為的多。

- 上午手動取 `cpu.stat` 差值：(1309 − 560) / (7051 − 4679) = 749 / 2372 = 31.6%。但這兩次取值之間有大段閒置時間，閒置時 throttle 次數幾乎為零，把比例拉低了。
- 下午只在壓測期間取差值，同樣設定是 **79–89%**（§4.2）。
- 原因：API server 程序（HTTP、tokenize）也在同一個 container 裡，和 6 條 OMP 執行緒一起搶 6 核的配額。
- 下午的短測（§4.2 的 A）同樣設定只跑出 162.23，但連續 8 分鐘的複驗是 **179.79**，和上午的 179.01 一致。所以上午約 +19% 的吞吐量進步是真的，162 是短測的偏低值。
- 但同一次複驗的 throttling 是 **98.5%**：少了一條執行緒，等待變少了，瓶頸本身卻還在。

---

## 4. 第二階段：kubelet 層修正（CPU Manager）

### 4.1 實驗設計

§3 的修正是在「應用層」把執行緒數和 limit 對齊。這一節驗證「kubelet 層」的做法：

- **CPU Manager static policy**：
  - Guaranteed QoS（requests = limits，且是整數）的 pod 會拿到**獨佔的核**，用 cpuset 綁死，不和別人共用。
  - 理論上，同一台節點上的其他 pod 再怎麼搶 CPU，也不會影響它。
- **CCX（Core Complex）**：
  - AMD EPYC 把核分成好幾組，每組共用一塊 L3 cache。
  - 執行緒放在同一個 CCX 裡，L3 命中率比較高；跨 CCX 要經過 Infinity Fabric，延遲比較高。

**干擾負載**（業界叫 noisy neighbor）：同一台節點上、跟 vLLM 搶 CPU 的其他 pod。這裡用 `stress-ng` 開 6 個 CPU 滿載的 worker 來模擬，對應真實環境裡共用節點的批次任務或其他服務。

| 案例 | CPU Manager | QoS | 綁核 | 干擾負載 |
|---|---|---|---|---|
| A | none | Burstable 4/6 | 0-5 | 無 |
| B | none | Burstable 4/6 | 0-5 | 有（stress-ng） |
| C | static | Guaranteed 6/6 | auto | 吵 |
| D | static | Guaranteed 6/6 | auto | 無 |

**預期**：B 比 A 慢很多（共享核被搶），C 和 D 差不多（獨佔核不受影響）。

```bash
make cpu-topology                 # 先看 L3 分組，存到 bench/results/topology-<日期>.txt
./bench/experiments-cpumanager.sh # A→D 約 45–60 分鐘
make experiments-ccx              # 同 CCX vs 跨 CCX；只有一組 L3 時會直接說明並結束
```

結果在 §4.2。

### 4.2 結果（14:49–15:03 實測）

設定：c=8、每個案例 80 個請求、先暖機 16 個請求不算。壓測工具是跑在 k3s-server 上的 Job，不經過筆電網路。throttled 是**只在壓測期間**取 `cpu.stat` 差值算出來的。

| 案例 | Policy | QoS | 實際 cpuset | OMP 執行緒 | 干擾負載 | tok/s | p50 (s) | p95 (s) | throttled |
|---|---|---|---|---|---|---|---|---|---|
| A | none | Burstable 4/6 | 0-7（共享） | 0–5（6 條） | 無 | 162.23 | 6.367 | 6.484 | 89.0% |
| B | none | Burstable 4/6 | 0-7（共享） | 0–5（6 條） | 吵 | 172.20 | 5.972 | 6.049 | 79.2% |
| C | static | Guaranteed 6/6 | **1-6（獨佔）** | 1–5（5 條） | 吵 | 208.94 | 4.881 | 5.060 | 29.3% |
| D | static | Guaranteed 6/6 | **1-6（獨佔）** | 1–5（5 條） | 無 | **212.15** | **4.818** | **4.881** | **28.2%** |

80 個請求全部成功，4 個案例都沒有錯誤。

**持續 8 分鐘的複驗（15:43–16:08）**：bind 0-5（Burstable）連續 640 個請求，吞吐量 179.79 tok/s、throttled 98.5%。接著用 `bench/grafana-sustained.sh` 讓 static + Guaranteed 連續跑 800 個請求，全部成功。吞吐量 **213.05 tok/s**、p50 4.802 s、p95 4.829 s，和 D 案例的 212.15 tok/s 一致。throttled 是 35.7%，比短測的 28% 高一些：負載時間越長，被暫停的週期越多，所以 28% 偏樂觀，**持續負載下約 36%** 比較接近實際。

![A、B：policy none](img/aws/21-cpumanager-A-B.png)
![C、D：policy static](img/aws/22-cpumanager-C-D.png)

每個案例下面那行是腳本記錄的狀態：`標籤|設定|QoS|Cpus_allowed_list|OMP 核心|throttled 比例`。

**結果 1：static + Guaranteed 大勝。**

- D 對 A：吞吐量 **+30.8%**，p50 **−24.3%**，p95 **−24.7%**。
- C 對 B（都有干擾負載）：吞吐量 +21.3%。
- throttling 從 79–89% 降到 28–29%。

**為什麼**：關鍵在 cpuset 改變了 vLLM「看到」的 CPU 數量。

1. policy none 時，pod 的 `Cpus_allowed_list` 是 **0-7**，vLLM 以為自己有 8 顆核可用。我們手動綁了 6 條 OMP 執行緒，但 API server 程序還要用 CPU，總需求超過 limit 6，每個 CFS 週期都被暫停。
2. static policy 時，kubelet 給 Guaranteed pod **獨佔的 1-6**（CPU 0 是 `reserved-cpus`，留給系統和 k3s）。vLLM 的 auto 模式看到只有 6 顆，自己切成「**5 條 OMP 推論執行緒（1–5）+ 1 顆（6）給 API server**」。總需求剛好塞進配額，throttling 大幅下降。
3. 獨佔核也代表其他 pod 不會被排到 1-6，OMP 執行緒不會被搬來搬去，L1/L2 cache 比較熱。

**結果 2：干擾負載在這兩種設定下都沒造成明顯影響。**

- C 對 D 只差 1.5%，符合「獨佔核不受其他 pod 影響」的預期。
- 但 **B 也沒有比 A 慢，反而快了 6%**，這跟預期（B 會慢很多）不符。原因：
  - 干擾負載 `stress-ng` 開 6 個 worker，但 `requests` 只有 **100m**。vLLM 的 requests 是 4 CPU。
  - CPU 不夠分時，Linux CFS 按 `cpu.weight`（由 requests 換算）分配，比例大約 4000 : 100，vLLM 幾乎拿到它要的全部 CPU。
  - 所以在 policy none 下，**requests 已經在保護 vLLM**。真正拖慢它的是自己的 limit 造成的 throttling，不是干擾負載。
  - B 比 A 快的 6% 落在量測誤差內：同樣設定的連續壓測是 179.79，A 的 162.23 偏低。
- **要讓干擾負載真的影響 policy none 的 pod**，它的 requests 要接近對方（例如也是 4 CPU）。這是下一輪可以補的實驗。

**結果 3：CPU 0 的保留是有作用的。** D 的 cpuset 是 1-6 而不是 0-5，表示 `reserved-cpus=0` 生效，系統程序、kubelet、kube-proxy 和網路中斷不會跟推論執行緒搶同一顆核。

**代價**：

- Guaranteed 要求 requests = limits，這 6 顆核就算閒置也不能給別人用，節點的裝箱密度下降。
- 切換 policy 要 drain 節點，而且要刪掉 kubelet 的 `cpu_manager_state`，所以只適合在節點建立時就決定好，不適合線上頻繁切換。
- 適合：延遲敏感、CPU 密集、長時間佔用的工作負載，像推論服務。不適合：大量小型、突發性的服務。

**每百萬 token 成本**（同 §9.1 的配置，每小時 US\$0.5874）：

| 設定 | tok/s | 每 1M token |
|---|---|---|
| 上午：auto 綁核 | 150.65 | 約 US\$1.08 |
| Burstable + bind 0-5（連續 8 分鐘） | 179.79 | 約 US\$0.91 |
| static + Guaranteed（連續 8 分鐘） | 213.05 | **約 US\$0.77** |

同樣的機器、同樣的錢，只改 kubelet 的 CPU 分配方式，每百萬 token 便宜約 15%；和完全沒調整的預設值比，便宜約 29%。

---

## 5. Profiling：修正之後，CPU 時間花在哪

§4 的 static + Guaranteed 把 throttling 從 98.5% 降到 35.7%，但沒有降到 0。這一節用 `perf` 直接看函式層級的熱點，回答：**修正後那 6 顆獨佔核的時間在做什麼？剩下的 throttling 從哪來？**

### 5.1 怎麼量（`make profile-load`）

```bash
make profile-load
```

腳本 `bench/profile-under-load.sh` 依序做：

1. **暖機**：先送 16 個請求，讓 JIT 編譯、快取都就緒，暖機期間不量。
2. **背景負載**：在叢集內起一個壓測 Job（並發 8、600 個請求，約 6–7 分鐘）。
3. **等 60 秒進入穩定狀態**，才開始量。
4. 用 Ansible（`ansible/playbooks/profile.yml`）在推論節點上跑：
   - `perf stat -a`：整台機器 60 秒的硬體計數器（cycles、instructions、cache-misses）。
   - `perf record -a -g -F 99 -e cpu-clock`：30 秒、每顆 CPU 每秒取樣 99 次，連同呼叫堆疊。
   - 產生 top-dso / top-symbols 報告和 flame graph（Brendan Gregg 的 FlameGraph 腳本）。
5. 打包取回本機 `bench/perf/out/<節點>/`。

幾個設計細節：

- **為什麼是 99 Hz 不是 100 Hz**：核心很多計時器是每 10 ms 觸發一次，用 100 Hz 會跟它們同步，永遠取樣到同一個時間點，結果有偏差。
- **為什麼用 `cpu-clock`**：它是軟體計時器，在 VM 上一定能用；硬體事件（cycles）在某些雲端 VM 上會被隱藏。這次 m7a 上硬體計數器其實是開放的（§5.4）。
- **為什麼量整台（`-a`）**：要同時看到 vLLM、閒置、其他系統程序的比例，才知道配額是不是被用滿。

**量的是哪個設定**：§4 的 **CPU Manager static + Guaranteed（6/6），OMP auto**。量完後到 pod 裡確認（`/proc/<pid>/environ`）：

| 程序 | 看到的設定 |
|---|---|
| `VLLM::Worker` | `OMP_NUM_THREADS=5`、`KMP_AFFINITY=...proclist=[1,2,3,4,5]`、`KMP_BLOCKTIME=5`、`KMP_TPAUSE=0` |
| `VLLM::EngineCor`、API server | 沒有綁核設定，跑在 pod 的 6 顆核上（實際上主要在核 0） |

也就是 §4 說的「5 條推論執行緒綁核 1–5 + 核 0 給 API server 和排程器」。`KMP_*` 這幾個值不是我們設的，是 vLLM 的 CPU 後端偵測到 `LD_PRELOAD` 裡有 Intel OpenMP（`libiomp5.so`）後自己設定的。

### 5.2 結果：8 顆 vCPU 的時間分配

整台 8 顆 vCPU × 30 秒 × 99 Hz ≈ 23,760 個樣本，跟實際拿到的數量一致，所以下面每個百分比都是「占整台 8 顆的比例」。

![static + Guaranteed 下 8 顆 vCPU 的時間分配](img/aws/26-cpu-breakdown-static.png)

| 類別 | 占整台 | 約幾顆 CPU | 主要函式 |
|---|---|---|---|
| JIT 產生的矩陣運算 | 34.5% | 2.76 | `[perf-<pid>.map]`（執行期才產生的機器碼，perf 讀不到符號） |
| 其他推論計算 | 14.9% | 1.19 | ATen 的 elementwise（`where`、`fill`、`copy`、`mul`、`argmax`）、vLLM 的 `cpu_attention::TileGemm82<BFloat16>`、oneDNN `brgemm_matmul` |
| **OMP 空轉等待** | **11.5%** | **0.92** | `libiomp5` `kmp_flag_64<false,true>::wait` |
| **`sched_yield` 忙等** | **6.9%** | **0.55** | EngineCore 的 `os.sched_yield()` 5.5%、Worker 的 1.4% |
| 排程器其他 Python | 7.0% | 0.56 | EngineCore 的 `_PyEval_EvalFrameDefault` |
| 其他程序 | 1.2% | 0.10 | k3s、containerd、vault、loki、promtail |
| 閒置 | 24.1% | 1.93 | `swapper` / `cpuidle_enter_state` |

**vLLM pod（Worker + EngineCore）合計 74.6%，也就是 5.97 顆，幾乎正好等於 limit 6。** 修正後 pod 仍然頂在配額上，這和 §4.2 剩下的 35.7% throttling 一致。旁邊閒著的 1.93 顆是 CPU Manager 保留給系統和其他 pod 的共享池，pod 本來就不能用。

### 5.3 Flame graph

![static + Guaranteed 的 flame graph（底部）](img/aws/25-flamegraph-static.png)

怎麼讀：

- **橫軸**是樣本占比，越寬代表花越多時間；左右順序只是字母排序，沒有時間意義。
- **縱軸**是呼叫堆疊，下面呼叫上面。
- 最底下一層是程序名稱：左邊 `VLLM::EngineCor`（排程器，12.4%）、中間 `VLLM::Worker`（推論計算，62.2%）、右邊 `swapper`（閒置，24.1%）。
- Worker 裡最寬的是 `[perf-123617.map]`（JIT 機器碼）；右邊那塊橘色的 `kmp_flag_64<false,true>::wait` 就是 OMP 空轉。
- EngineCore 左上那疊一路往上是 `cfunction_vectorcall` → `__sched_yield` → 進核心的 `do_sched_yield`。

原始互動版 SVG 在 `bench/perf/results/flamegraph-static-20261203.svg`，用瀏覽器開可以點擊放大、搜尋函式。

### 5.4 硬體計數器（`perf stat -a`，60 秒）

| 指標 | 數值 | 換算 |
|---|---|---|
| task-clock | 480,035 ms | 60 秒 × 8 顆，整台都算進來 |
| cycles | 1.337 × 10¹² | 每秒 2.23 × 10¹⁰；以 3.7 GHz 估約 6 顆在跑，和 §5.2 的 74.6% 吻合 |
| instructions | 1.577 × 10¹² | — |
| **IPC** | **1.18** | instructions ÷ cycles |
| cache-misses | 4.83 × 10⁹ | 每千條指令約 3.1 次（MPKI） |
| context-switches | 329,817 | 每秒約 5,500 次 |
| cpu-migrations | 9,824 | 每秒約 160 次 |

IPC 1.18 不算高，但這是整台平均，裡面有 18% 的時間在空轉，所以**不能直接拿來判斷 GEMM 是受限於計算還是記憶體頻寬**。要回答這題，要把空轉拿掉以後只量 Worker 的計算執行緒，或用 AMD uProf 看各函式的 IPC 和 L3 miss（§11）。

### 5.5 解讀：剩下的 throttling 從哪來

把「OMP 空轉」和「`sched_yield` 忙等」加起來：11.5% + 6.9% ≈ **18% 的整台 CPU，約 1.44 顆，等於 pod 配額的 24% 拿去「等」而不是「算」**。

![空轉怎麼變成 throttling：示意時間軸與實測配額分配](img/aws/27-spin-vs-quota.png)

- 上半是**示意圖**：OpenMP 把一段計算平分給 5 條執行緒，每條做完要在 barrier 等最慢的那條，之後主執行緒還有一段 Python 序列工作。`KMP_BLOCKTIME=5` 時，先做完的執行緒原地空轉（橘色），空轉算 CPU 時間，會扣配額；`KMP_BLOCKTIME=0` 時改成睡覺（不扣配額），代價是下一段開始時要被喚醒（深色）。
- 下半是**實測**：每 100 ms 週期的 600 ms 配額，pod 用掉約 597 ms；其中約 147 ms 是 OMP 空轉加 `sched_yield` 忙等。配額每個週期都被用滿，任何一點額外的 CPU 需求就會撞上上限、被 throttle。

**1. OMP 空轉（11.5%）**
- Intel OpenMP 的執行緒做完手上的工作後，不會馬上睡覺，而是先原地空轉 `KMP_BLOCKTIME` 毫秒，等下一批工作。Intel 的預設是 200 ms，vLLM 把它改成 **5 ms**（§5.1）。
- 這樣做是為了延遲：LLM decode 每一步都是一連串很短的平行區段，執行緒如果每段之間都去睡覺，喚醒的成本會很高。
- 代價是空轉也算 CPU 時間。這個 pod 是 Guaranteed，配額正好 6 顆，空轉燒掉的就是配額。5 ms 還在空轉 11.5%，代表平行區段之間的空檔大多不到 5 ms，執行緒幾乎從來沒睡著。
- **這是假設**：「空轉燒掉配額 → 造成剩下的 throttling」。§5.6 用實驗驗證（結果：成立，但它不是瓶頸）。

**2. `sched_yield` 忙等（6.9%）**
- EngineCore 的堆疊是 `builtin_next` → `gen_iternext` → `os.sched_yield()` 和 `time.monotonic()`，是一個 Python 迴圈在反覆讓出 CPU、看時間。
- 看起來是 vLLM 程序之間用共享記憶體傳訊息時的忙等迴圈（推測，還沒用 py-spy 確認到 Python 函式）。
- `sched_yield` 只是把 CPU 讓給同一顆核上的其他執行緒；沒人要用時會立刻回來繼續轉，**一樣在燒 quota**。

**3. 兩個次要觀察**
- **大部分 elementwise kernel 走 AVX2**：`torch.backends.cpu.get_cpu_capability()` 回傳 `AVX512`，表示 PyTorch 整體選了 AVX-512；但 `where`、`fill`、`copy`、`mul`、`argmax` 這些 kernel 的符號是 `at::native::AVX2::...`，同時 `Sleef_finz_expf16_u10avx512f`（exp）又是 AVX-512。比較可能的解釋是 PyTorch 逐個 kernel 決定，有些 kernel 沒有 AVX-512 版本就退回 AVX2（推測，還沒對照原始碼）。這部分只占約 7%，就算全部換成 AVX-512 影響也有限。
- **JIT 程式碼沒有符號**：占比最大的 34.5% 是執行期產生的機器碼，最可能是 oneDNN 的 brgemm GEMM kernel（同一份堆疊裡有 `dnnl::impl::cpu::x64::matmul::brgemm_matmul_t`）。設定 `ONEDNN_JIT_PROFILE=1` 讓 oneDNN 寫出 `/tmp/perf-<pid>.map` 才能解析；但容器有自己的 PID namespace，節點上的 perf 找不到容器裡的檔案，要把 map 檔以節點上的 PID 命名複製出來。

### 5.6 驗證：改 `KMP_BLOCKTIME`（`make experiments-blocktime`）

**假設**：OpenMP 執行緒空轉在燒配額。讓執行緒做完就睡（`KMP_BLOCKTIME=0`），空轉應該消失、throttling 應該下降。吞吐量會不會上升不一定：睡著的執行緒要被喚醒，decode 每一步之間的空檔又很短，喚醒成本可能吃掉省下的配額。

**第一個障礙：環境變數設了沒用。** 在 isvc 加 `KMP_BLOCKTIME=0` 後，讀 vLLM 原始碼（`vllm/utils/ompmultiprocessing.py`，`OMPProcessManager.configure_omp_envs`）才發現它在啟動 Worker 前直接寫死：

```python
# The time(milliseconds) that a thread should wait after
# completing the execution of a parallel region, before sleeping.
# A value of 5 masks thread underutilization.
# Set to 1 when debugging thread utilization issues.
envs_dict["KMP_BLOCKTIME"] = "5"
```

vLLM 的作者自己寫了：**5 ms 會掩蓋執行緒閒置**。這正是 §5.2 看到的現象：執行緒在等，但看起來在忙。

**做法：不改 image，只換一個檔案。** 腳本從 pod 裡複製出這個檔案，只改那一行：

```python
envs_dict["KMP_BLOCKTIME"] = os.environ.get("VLLM_KMP_BLOCKTIME", "5")
```

存成 ConfigMap，用 `subPath` 掛回原路徑，只蓋掉這個檔案。沒設 `VLLM_KMP_BLOCKTIME` 時行為和原本完全一樣；拿掉掛載就還原。

**第二個障礙：怎麼確認值真的生效。**

- 一開始讀 `/proc/<Worker pid>/environ`，結果只看到 `OMP_NUM_THREADS=5`，看不到 `KMP_BLOCKTIME`。
- 原因：`/proc/<pid>/environ` 是程序 **exec 時**的環境變數。Worker 若是 `fork()` 出來的，它用的是父程序記憶體裡的 `os.environ`（vLLM 剛寫進去的值），但 `/proc` 仍顯示父程序當初那份。
- 改用 Intel OpenMP 的 `KMP_SETTINGS=1`：執行時初始化時，會把**實際採用的設定**印到 stderr（也就是 pod log）。log 裡出現 `KMP_BLOCKTIME='0'`，才開始量。

**設計**：每個階段 c=8、400 個請求，前面都暖機；量吞吐量、延遲、只取負載期間的 throttling。

**結果**（17:06–17:37，static + Guaranteed 6，c=8，每組 400 個請求）：

| `KMP_BLOCKTIME` | tok/s | p50（秒） | p95（秒） | throttling | OpenMP 回報 |
|---|---|---|---|---|---|
| A：5（vLLM 預設，未改檔案） | **213.17** | **4.801** | **4.823** | 36.5% | — |
| C：1 | 210.33 | 4.869 | 4.891 | 29.2% | `0 1` |
| B：0（做完就睡） | 187.05 | 5.469 | 5.525 | **0.0%** | `0` |

![KMP_BLOCKTIME 實驗結果](img/aws/28-blocktime-result.png)

**解讀：假設的一半成立，另一半被推翻。**

- **成立：空轉確實在燒配額。** 把空轉關掉（0），throttling 從 36.5% 直接降到 **0%**；改成 1 ms 降到 29.2%，方向一致。§5.5 剩下的 throttling 主要就是 OpenMP 空轉造成的。
- **推翻：throttling 降低不代表變快。** 0 的吞吐量反而少 **12%**、p50 慢 0.67 秒。執行緒每段計算都要重新被喚醒，decode 每一步之間又只有很短的空檔，喚醒成本比被 throttle 還貴。
- **所以 vLLM 預設的 5 ms 是對的取捨**：用一些空轉（和隨之而來的 throttling）換掉喚醒延遲。剩下的 36% throttling **不需要修**，它是這個取捨的副作用，不是瓶頸。
- **給 SRE 的教訓**：throttling 是一個訊號，不是目標。§3–§4 的 98.5% 是真問題（執行緒數超過配額，計算被整批卡住，修掉後 +18.5%）；這裡的 36% 不是。分辨兩者要靠實驗，不能只看 Grafana 上的數字高低。

**這次實驗的限制**：

- 每組只跑一次。A 的 213.17 和下午連續 8 分鐘的 213.05（§4.2）幾乎一樣，所以機器狀態穩定；但 1 和 5 只差 1.3%，在雜訊範圍內，不能說 1 比較差。
- 原本規劃的 A2（掛著改過的檔案、不設變數、應該等於 5）在 isvc 變 Ready 前就超時，沒有量到，所以「改檔案本身不影響效能」還沒有直接證明。B 和 C 的 throttling、吞吐量都隨設定改變，代表改的值確實有生效。
- OpenMP 回報欄裡的 `0` 在 B、C 都出現，不只來自 Worker（API server、EngineCore 的 OpenMP 執行時也會印出自己的設定）。C 看到了 `1`，加上 B 的 throttling 降到 0，可以確認 Worker 有拿到設定的值。

### 5.7 量測的限制

- 只量了 30 秒、一個設定（static + Guaranteed）。修正前（auto、Burstable）的 profile 還沒量，所以還不能說「修正前空轉比較多」。
- `perf record -a` 也會量到 perf 自己和其他系統程序，但合計只有 1.2%。
- 百分比是取樣估計：23,760 個樣本下，10% 左右的項目標準差約 0.2 個百分點（二項分布）。
- 「排程器忙等是共享記憶體佇列」是根據堆疊形狀推測，還沒有對到 Python 原始碼。

---

## 6. 同一套方法用在資料庫：PostgreSQL（`make pgbench`）

§3–§5 的結論是「平行度要和 CPU 配額對齊」。這一節換成資料庫，看同一個結論是否成立：同一台 m7a.2xlarge（EPYC 9R14）、同一個 CPU Manager static policy、同樣量吞吐量、延遲、throttling，最後再跑 perf。

### 6.1 設計

- **負載**：pgbench 的唯讀測試（`-S`），每筆交易是一次主鍵查詢。資料用 scale 100（1000 萬筆，約 1.5 GB），全部放在 `shared_buffers=4GB` 裡，不碰磁碟，所以結果由 CPU 決定。
- **用戶端**：pgbench 以 Job 的形式跑在 k3s-server（另一台機器），不在被測的節點上搶 CPU。
- **為了騰出核心**：先刪掉 vLLM（它占了 6 顆獨佔核，整台只有 8 顆）。
- **兩種設定，CPU 配額一樣都是 4 顆**：

| 設定 | requests / limits | 能跑在哪些核 | 配額 |
|---|---|---|---|
| Burstable | 2 / 4 | 共享池 0-7（8 顆都能用） | 每 100 ms 400 ms |
| Guaranteed | 4 / 4 | CPU Manager 分到的獨佔核 1-4 | 每 100 ms 400 ms |

  兩邊能用的 **CPU 時間**一樣多，差別只在**能用哪些核**。
- **掃描並行連線數**：1、2、4、8、16、32，各跑 45 秒，前面先暖機 15 秒。PostgreSQL 每個連線是一個獨立的程序，連線數就是可以同時跑的程序數。
- 資料庫密碼由腳本在叢集內隨機產生，存在 Secret 裡，不進 repo。

### 6.2 結果

![PostgreSQL：Burstable vs Guaranteed](img/aws/29-pgbench-burstable-vs-guaranteed.png)

| clients | Burstable tps | Guaranteed tps | Burstable 延遲 | Guaranteed 延遲 | Burstable throttling | Guaranteed throttling | 用掉的 CPU（B / G） |
|---|---|---|---|---|---|---|---|
| 1 | 6,902 | 7,097 | 0.145 ms | 0.141 ms | 0% | 0% | 0.21 / 0.21 顆 |
| 2 | 13,837 | 14,010 | 0.145 | 0.143 | 0% | 0% | 0.40 / 0.39 |
| 4 | 26,572 | 26,652 | 0.151 | 0.150 | 0% | 0% | 0.82 / 0.82 |
| 8 | 49,570 | 49,320 | 0.161 | 0.162 | 0% | 0% | 1.64 / 1.61 |
| 16 | **84,394** | 81,809 | **0.190** | 0.196 | 0.9% | 0% | 3.25 / 3.13 |
| 32 | 89,571 | **98,723** | 0.357 | **0.324** | **97.0%** | 26.1% | 4.03 / 4.00 |

（原始資料：`bench/results/pgbench.csv`）

### 6.3 解讀

**1. 配額還沒用滿時（1–16 clients），兩邊幾乎一樣。**
- 每個連線大部分時間在等網路來回（用戶端在另一台機器），每筆交易只用掉約 30 µs 的 CPU，所以 16 個連線也才用 3.1–3.3 顆。
- 16 clients 時 Burstable 略快 3%：它可以把程序分散到 8 顆核上，排隊比較少；Guaranteed 只有 4 顆核。**配額沒滿時，多一點可用的核是好處。**

**2. 配額用滿時（32 clients），Guaranteed 多做了 10.2% 的工作。**
- 兩邊都用掉了 4.0 顆 CPU，但 Guaranteed 每秒多處理 9,152 筆交易，平均延遲少 9%。
- 換算成每筆交易花的 CPU 時間：Burstable **45.0 µs**，Guaranteed **40.5 µs**。同樣的工作，Burstable 多花了 11% 的 CPU。
- 原因和 vLLM 的 98.5% 是同一件事：32 個程序可以同時散在 8 顆核上跑，每 100 ms 的 400 ms 配額大約 50 ms 就燒完，剩下的時間整個 pod 被暫停（throttling **97%**）。程序在 8 顆核之間跳來跳去，快取也比較冷。Guaranteed 最多同時只有 4 顆核在跑，永遠不會「提早燒完」，只在週期邊界偶爾碰到上限（26%）。

**3. 結論：「平行度要和配額對齊」在資料庫上也成立，但只在配額用滿時才重要。**

| | vLLM（LLM 推論） | PostgreSQL（OLTP 唯讀） |
|---|---|---|
| 平行度來源 | OpenMP 執行緒數 | 連線數（一個連線一個程序） |
| 問題出現時 | 一直都在滿載 | 連線數多到把配額用滿時 |
| Burstable / 未對齊的 throttling | 98.5% | 97.0% |
| 改成獨佔核後 | 35.7%，吞吐量 +18.5% | 26.1%，吞吐量 +10.2% |

**給資料庫維運的實務建議**：
- **連線池大小要對齊 CPU 配額**：用 PgBouncer 這類連線池把同時執行的查詢數限制在接近核心數，效果和 Guaranteed 類似，而且不需要 CPU Manager。
- **重要的資料庫用 Guaranteed QoS**：在負載尖峰（配額用滿）時，獨佔核能多擠出約 10% 的吞吐量、延遲也比較穩。

### 6.4 Profiling：16 clients、Guaranteed

和 §5 同一套工具：16 個連線、Guaranteed（4 顆獨佔核）持續壓測時，在節點上跑 `perf record -a`（30 秒，23,760 個樣本）和 `perf stat -a`（30 秒）。這段期間 pgbench 量到 82,512 tps、平均延遲 0.194 ms，跟 §6.2 的 16 clients 一致。

![PostgreSQL 的 flame graph（底部）](img/aws/30-flamegraph-postgres.png)

原始互動版：`bench/perf/results/flamegraph-postgres-20261203.svg`。

**整台 8 顆 vCPU 的時間：**

| 程序 | 占整台 | 約幾顆 CPU |
|---|---|---|
| `postgres`（所有連線的後端程序） | 36.9% | 2.95 |
| `swapper`（閒置，以及閒置核上處理網路中斷） | 61.8% | 4.94 |
| 其他（loki、vault、k3s-agent…） | 1.3% | 0.10 |

**`postgres` 的 36.9% 花在哪：**

| 類別 | 占整台 | 占 postgres 的比例 | 主要函式 |
|---|---|---|---|
| PostgreSQL 本身（解析、規劃、執行查詢、讀 shared buffers） | 約 15.6% | 約 42% | `postgres`（13.2%）、`libc`（2.5%）；官方 image 沒有符號，只看得到位址 |
| **把結果送回用戶端** | 13.0% | 35% | `sendto` → `tcp_sendmsg` → `ip_output` → `vxlan_xmit`（Pod 網路的 VXLAN 封裝） |
| 等待、接收下一個請求 | 4.8% | 13% | `epoll_wait`、`recvfrom` |
| 其他核心工作（排程、page fault…） | 約 3.5% | 約 10% | `__schedule`、`finish_task_switch` |

**硬體計數器（`perf stat -a`，30 秒）：**

| 指標 | PostgreSQL（16 clients） | 對照：vLLM（§5.4） |
|---|---|---|
| IPC | **0.79** | 1.18 |
| cache misses / 千條指令（MPKI） | **23.9** | 3.1 |
| context switches / 秒 | **約 140,000**（每筆交易約 1.7 次） | 約 5,500 |
| cpu-migrations / 秒 | 約 33,000 | 約 160 |

**解讀：**

- **一筆主鍵查詢，資料庫本身只占不到一半。** 其餘大部分是 Linux 網路堆疊：每筆交易都要收一個封包、送一個封包、睡一次再被喚醒。PostgreSQL 執行查詢本身很快（資料都在記憶體裡），貴的是「一來一回」。
- **Kubernetes 的網路也有成本。** k3s 預設用 flannel 的 VXLAN overlay：每個送出的封包都要再包一層 UDP 標頭（`vxlan_xmit`，整台 4.3%），經過 Service 的 netfilter 規則（`nft_do_chain`，3.5%）。這些都算在資料庫的 CPU 裡。
- **跟 vLLM 的差別是兩種完全不同的 CPU 工作。** vLLM 是長時間的矩陣運算，IPC 高、快取命中好、很少切換；PostgreSQL 點查詢是大量很短的系統呼叫和程序切換，IPC 低、MPKI 高 8 倍，每秒切換 14 萬次。所以在 PostgreSQL 上，「獨佔核」的好處除了不提早燒完配額，也包括程序留在同一組核上、快取比較熱（§6.3 每筆交易的 CPU 時間 45.0 → 40.5 µs）。
- **能怎麼優化（這次沒有實作）：** 減少來回次數（批次查詢、pipeline 模式）；用連線池把同時執行的查詢數壓在核心數附近；對延遲敏感的資料庫，改用不經 overlay 的網路（hostNetwork，或不封裝的 CNI 模式），省下 VXLAN 和 netfilter 的開銷。
- **限制：** 官方 postgres image 的執行檔沒有除錯符號，flame graph 上 PostgreSQL 內部的函式只看得到位址；要看到 `ExecutorRun`、`index_getnext` 這些名稱，要裝 `postgresql-17-dbgsym`。`swapper` 裡也有一部分是閒置核在處理網路中斷，這部分不算在 pod 的配額裡。

### 6.5 限制

- 每個點只跑一次，每次 45 秒。16 clients 的 3% 差距在雜訊範圍內；32 clients 的 10% 和 throttling 97% vs 26% 的差距大很多，結論方向可信。
- 用戶端在 k3s-server（4 vCPU）上，32 個連線時用戶端本身可能也接近飽和；但兩種設定用同一個用戶端，比較仍然公平。
- 只測了唯讀。寫入會碰到 EBS 和 WAL，結果會受磁碟影響，那是另一個實驗。

---

## 7. 跟 GCP 比

| 環境 | 機型 | c=8 tok/s | p50 (s) |
|---|---|---|---|
| GCP（之前） | C3D（AMD Genoa） | 180.52 | 5.653 |
| AWS（上午，bind 0-5） | m7a.2xlarge（AMD Genoa） | 179.01 | 5.690 |
| AWS（下午，static + Guaranteed） | m7a.2xlarge（AMD Genoa） | **212.15** | **4.818** |

上午修正後和 GCP 差不多（差 0.8%）。下午改用 CPU Manager 後，比 GCP 高 17.5%。**同一套 manifest 換雲端效能可以重現，前提是 CPU 設定要和節點對齊。**

---

## 8. CCX（L3 拓撲）實驗：這個機型做不了

- 原本的設計：同樣 4 條執行緒，放在同一個 CCX 和分散到兩個 CCX，比較 L3 命中率對推論速度的影響。
- §1.1 的拓撲顯示 m7a.2xlarge 的 8 個 vCPU 全在同一個 CCX，`experiments-ccx.sh` 偵測到只有一組 L3，就直接結束。
- 要做這個比較至少要 m7a.4xlarge（16 vCPU）。目前 Spot 配額是 8 vCPU，提升申請還在處理。

---

## 9. 成本

### 9.1 每百萬 token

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

---

## 10. 學到的

1. **「limit 和執行緒數要對齊」**
   - CFS quota 限的是 CPU 時間，不是核數。執行緒比 limit 多，就會每個週期都被 throttle。
   - 平行運算要等最慢的那條，所以損失被放大。
   - 應用層手動綁核只解決一半；**CPU Manager static + Guaranteed** 讓應用看到正確的 CPU 數量，才真正解決：throttling 98.5% → 35.7%，吞吐量 +18.5%（同樣連續壓測 8 分鐘）。
2. **requests 和 limits 的作用不一樣**：requests 決定 CPU 不夠分時的權重（保護你不被同節點的其他 pod 搶），limits 決定你最多能用多少（用太多會被 throttle）。這次真正傷效能的是自己的 limit，不是其他 pod。
3. **先看硬體拓撲再設計實驗**：m7a.2xlarge 的 8 個 vCPU 都是實體核、共用一塊 L3，所以「跨 CCX」在這個機型上根本不存在。
4. **量測紀律**：
   - 暖機要丟掉。
   - 短測不要信 Grafana 的 rate，用計數器差值，而且只取負載期間（上午的 31.6% 和 Grafana 的 25% 都因為混入閒置時間而偏低）。
   - 壓測工具放在叢集內，排除網路抖動。
   - 同一條件跑兩次以上：同樣設定，短測 162、連續 8 分鐘 180，短測容易失準。
5. **用成本講效能**：同機器、同價錢，每百萬 token US\$0.91 → US\$0.77（−15%）。
6. **throttling 是訊號，不是目標**：98.5% 的 throttling 是真瓶頸（修掉 +18.5%）；修正後剩下的 36% 是 OpenMP 空轉的副作用，硬把它降到 0 反而慢 12%（§5.6）。
7. **讀原始碼比猜設定快**：`KMP_BLOCKTIME` 從外面設沒用，是讀 vLLM 原始碼才發現被寫死；驗證設定要問執行時本身（`KMP_SETTINGS`），不要只看 `/proc/<pid>/environ`。
8. **同樣是「CPU 時間」，內容可能完全不同**：vLLM 是矩陣運算（IPC 1.18、MPKI 3.1），PostgreSQL 點查詢有一半以上在核心網路堆疊（IPC 0.79、MPKI 23.9、每秒 14 萬次切換）。調校前先用 perf 看清楚是哪一種。

一分鐘摘要（STAR）：

> **S**：把一套原本跑在 GCP 的 LLM 推論 lab 用 Terraform 搬到 AWS，基準測試發現吞吐量比 GCP 低約 17%。
> **T**：找出原因並修正，要能用數據證明。
> **A**：Grafana 顯示 CPU throttling 約 90%。看 cgroup `cpu.stat` 確認是 CFS quota。再看 vLLM log，發現它自動開了 7 條 OpenMP 執行緒，但 container limit 是 6。先在應用層把綁核改成 6 條，但只在負載期間量測、連續壓測 8 分鐘後發現 throttling 仍有 98.5%。根本原因是 pod 看得到整台 8 顆核，算錯了自己能用多少。改開 kubelet CPU Manager static policy + Guaranteed QoS，讓 pod 拿到 6 顆獨佔核。量測腳本也改成：叢集內壓測、暖機不算、只取負載期間的計數器差值。
> **R**：同樣連續壓測 8 分鐘，throttling 從 98.5% 降到 35.7%，吞吐量從 179.79 提升到 213.05 tok/s（+18.5%），p50 從 5.68 降到 4.80 秒；和完全沒調整的預設值（150.65）比是 +41%。比 GCP 的 180.52 高 18%，每百萬 token 成本從約 US\$0.91 降到 US\$0.77。

---

## 11. 還沒做的

- [x] CPU Manager static vs none（§4）。
- [x] 用 `perf` 做 profiling（§5，static + Guaranteed）。
- [x] `make experiments-blocktime`（§5.6）：0 讓 throttling 歸零但吞吐量 −12%，vLLM 預設的 5 是對的。
- [ ] blocktime 實驗補跑 A2（掛載改過的檔案但不設變數），並每組重複 3 次。
- [ ] 修正前（auto、Burstable）也跑一次 profiling，比較兩邊的空轉比例。
- [ ] PostgreSQL：每點重複 3 次；加上寫入測試（TPC-B）；用 PgBouncer 限制連線數，和 Guaranteed 比較效果；裝 dbgsym 看 PostgreSQL 內部函式；hostNetwork vs VXLAN 的差距。
- [ ] 用 AMD uProf 只量 Worker 執行緒的 IPC、L3 miss，判斷 GEMM 是受限於計算還是記憶體頻寬。
- [ ] `ONEDNN_JIT_PROFILE=1` 解析 JIT 符號；用 py-spy 確認 EngineCore 的忙等迴圈在哪個 Python 函式。
- [ ] CCX 實驗：需要 m7a.4xlarge 以上（等 Spot 配額）。
- [ ] 干擾負載實驗加強：把它的 requests 拉到 4 CPU，驗證 policy none 下的干擾。
- [ ] Burstable 下試 `VLLM_CPU_OMP_THREADS_BIND=0-4`，對照 static 的「5+1」是不是同樣效果。
- [ ] 同一套測試換 Intel（m7i）和 Graviton（m7g），比較每百萬 token 成本。
