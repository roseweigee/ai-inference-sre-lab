# 用 Kyverno 把平台規格寫成程式碼：不合規的部署直接被拒絕

**Kubernetes admission control · Kyverno 1.20 CEL 政策（ValidatingPolicy / GeneratingPolicy）· policy as code · 離線測試 + kind 端對端 + GitHub Actions**

| 做了什麼 | 結果 |
|---|---|
| 把仁寶 K8s 平台驗收時手動修的規格，寫成 6 條 Kyverno 政策 | requests/limits、probe、不能用 root、只准指定 registry 和固定 tag、必要標籤、新 namespace 自動帶 ResourceQuota + LimitRange |
| 用 Kyverno CLI 離線測試 | 16 個測試全過：合規的部署通過、每個壞掉的部署被它違反的那條規則抓到、平台 namespace 被排除、新 namespace 產生預設配額 |
| 端對端（本機 kind）與 CI | `make policy-kind` 實測：namespace 預設值自動產生，合規的部署被接受、8 個壞部署都被 Kyverno 在 admission 時拒絕；GitHub Actions 的 unit + e2e 兩個 job 也已通過（[run #2](https://github.com/roseweigee/ai-inference-sre-lab/actions/runs/47151988995)） |

相關文件：[AMD EPYC 上的 CPU 調校](AMD-EPYC-CPU-TUNING.zh-TW.md)（為什麼這裡**不**強制 CPU limit）、[AWS 平台建置](AWS-PLATFORM.zh-TW.md)。

---

## 1. 為什麼要做

在仁寶接手那座 3 個月沒上線的 Kubernetes 叢集時，24 項驗收裡最多的問題是**規格沒有被遵守**：服務沒寫 probe、沒設 requests/limits、namespace 沒有 ResourceQuota。當時用腳本掃描、一項一項修，7 個工作天修完 13 項。

但修完不代表以後不會再犯。下一個團隊新部署一個服務，同樣的問題又會回來。**檢查清單靠人記，政策靠系統擋。**

Kyverno 是 Kubernetes 的政策引擎，以 admission webhook 的形式運作：每一個要寫進叢集的物件（建立或更新 Pod、Deployment、Namespace…），API server 都會先送給 Kyverno 檢查。

| 模式 | 違反規則時 | 用在 |
|---|---|---|
| **Audit** | 照樣建立，但記一筆在 PolicyReport | 導入初期：先看現況有多少違規，不打斷任何人 |
| **Deny** | API server 直接拒絕，`kubectl apply` 會看到錯誤訊息 | 違規清乾淨之後：從此新的違規進不來 |

另外 Kyverno 會在背景定期掃描**已經存在**的物件，同樣寫進 PolicyReport，所以導入前就在跑的舊服務也看得到。

## 2. 版本注意：舊的 ClusterPolicy 已經不能用了

網路上大部分 Kyverno 範例（包括我自己以前的筆記）用的是 `kyverno.io/v1` 的 `ClusterPolicy`。這個寫法已經被淘汰：

- Kyverno 1.17 把 ClusterPolicy 列為 deprecated，1.18、1.19 只修重大問題，原定 1.20 移除（[Elastic 的 issue 整理了時程](https://github.com/elastic/cloud-on-k8s/issues/9336)）。
- 官方文件的政策類型總覽寫明：ClusterPolicy 在 v1.19 deprecated、v1.20 移除（[kyverno.io](https://kyverno.io/docs/policy-types/overview/)）。
- 升級文件寫明：v1.20 不再執行 ClusterPolicy、Policy、CleanupPolicy 等舊類型（[Upgrading Kyverno](https://kyverno.io/docs/installation/upgrading/)）。
- 取代它的是 `policies.kyverno.io/v1` 底下以 CEL 表達式撰寫的類型：validate → ValidatingPolicy、mutate → MutatingPolicy、generate → GeneratingPolicy、verifyImages → ImageValidatingPolicy（[Kyverno 1.19 發布說明](https://kyverno.io/blog/2026/08/20/announcing-kyverno-release-1.19)）。

所以這個 lab 全部用新類型寫，並用 **Kyverno CLI v1.20.0** 測試。

**CEL 是什麼**：Common Expression Language，Kubernetes 自己的 ValidatingAdmissionPolicy 也用它。寫法像一行程式：`object` 是要被檢查的物件，`.all(c, ...)` 是「每一個 c 都要符合」，`?.` 和 `orValue()` 處理「這個欄位可能不存在」。

## 3. 六條規則

規則都寫在 `policy/kyverno/policies/`，每個檔案開頭用註解寫了「為什麼」。

| # | 政策 | 檢查什麼 | 為什麼 |
|---|---|---|---|
| 10 | `require-requests-limits` | 每個容器有 `requests.cpu`、`requests.memory`、`limits.memory` | 排程器靠 requests 決定放哪台；沒設記憶體上限，一個容器 OOM 會拖垮同一台的鄰居（銀行簡訊平台那次 3 天的 OOM） |
| 20 | `require-probes` | 每個容器有 readinessProbe 和 livenessProbe（Job 除外） | 沒有 readiness，滾動更新會把流量送進還沒啟動好的 Pod；沒有 liveness，卡死的程序會永遠顯示 Running |
| 30 | `disallow-root` | `runAsNonRoot: true`、`allowPrivilegeEscalation: false`、不能 privileged | 容器逃逸時，root 程序在節點上也是 root。OpenShift 預設用 restricted SCC 擋；一般 Kubernetes 沒有政策就沒人擋 |
| 40 | `restrict-image-registries` | image 只能來自允許清單，而且要有固定 tag 或 digest，不能 `:latest` | 封閉網路的銀行裡，image 都要經過內部 Quay（掃描、oc-mirror 搬入）；`:latest` 讓「回滾到上一版」失去意義 |
| 50 | `require-labels` | Pod 有 `app.kubernetes.io/name` 和 `team` 標籤 | 半夜出事要知道找誰；成本報表要按團隊分 |
| 60 | `generate-namespace-defaults` | 新建 namespace 時自動產生 ResourceQuota 和 LimitRange | 仁寶那次手動幫 27 個 namespace 補 quota；讓標準變成預設值，而不是檢查清單上的一項 |

**刻意不做的一條：不強制 CPU limit。** CPU limit 就是 CFS 配額。[AMD 那份文件](AMD-EPYC-CPU-TUNING.zh-TW.md)量過：執行緒數和配額沒對齊時，throttling 可以到 98.5%。強制每個服務都設 CPU limit，等於強制每個團隊都去踩這個坑。所以這裡只要求 CPU **request**（給排程器用）和記憶體 **limit**（防 OOM 擴散）；要 Guaranteed QoS 的服務自己設。

### 一條規則長什麼樣

```yaml
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: require-requests-limits
spec:
  validationActions: [Audit]          # 先回報；make 的 e2e 會改成 Deny
  autogen:
    podControllers:
      controllers: [deployments, statefulsets, daemonsets, jobs, cronjobs]
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [pods]
  matchConditions:
    - name: not-a-platform-namespace
      expression: "!(request.namespace in ['kube-system','kyverno','monitoring', ...])"
  validations:
    - expression: >-
        object.spec.containers.all(c,
          has(c.resources) && has(c.resources.requests) &&
          'cpu' in c.resources.requests && 'memory' in c.resources.requests &&
          has(c.resources.limits) && 'memory' in c.resources.limits)
      messageExpression: "'... missing in: ' + <沒設的容器名稱>"
```

三個重點：

- **規則寫在 Pod 上，`autogen` 自動套到 Deployment 等控制器。** 如果只檢查 Pod，壞掉的 Deployment 會被接受，然後它產生的 Pod 才被擋，使用者只看到 ReplicaSet 一直建不出 Pod。autogen 讓檢查發生在 `kubectl apply -f deployment.yaml` 那一刻，錯誤直接回給下指令的人。
- **錯誤訊息要說出「哪個容器、缺什麼」**（`messageExpression`），開發者不用猜。
- **平台自己的 namespace 排除在外**（kube-system、kyverno、monitoring…），不然 Kyverno 會擋到自己和監控元件。

### 實作中踩到的坑：autogen 之後 `object` 指的不是 Deployment

一開始排除 namespace 的條件寫成 `object.metadata.?namespace.orValue('default') in [...]`。離線測試時，放在 kube-system 的 Deployment 本來應該被跳過，結果卻被判定違規（`Want skip, got fail`）。

原因：autogen 把 Pod 的規則改寫成適用 Deployment 時，會把 `object.metadata` 換成 Pod 範本的 `object.spec.template.metadata`，而 Pod 範本沒有 namespace 欄位，所以永遠拿到 `'default'`。改用 **`request.namespace`**（admission 請求本身帶的 namespace）之後，Pod 和 Deployment 都正確。

這種問題只看文件很難發現，所以每條規則都要有「應該通過」和「應該被跳過」的測試，不能只測「應該失敗」。

## 4. 測試

### 4.1 離線單元測試（`make policy-test`）

不需要叢集，只需要 Kyverno CLI（Mac：`brew install kyverno`）。`policy/kyverno/tests/` 裡有：

- `deployments.yaml`：1 個合規的部署、8 個各違反一條規則的部署（沒設資源、只設 CPU、沒 probe、用 root、privileged、Docker Hub 的 `nginx:latest`、沒 tag、少 team 標籤），再加 1 個放在 kube-system、應該被跳過的部署。
- `namespaces.yaml` 和 `generated-defaults.yaml`：建立 `team-a` 時，預期產生的 ResourceQuota 和 LimitRange。
- `kyverno-test.yaml`：寫明每個物件對每條政策的預期結果。

實際輸出（Kyverno CLI v1.20.0）：

```
| 1  | require-requests-limits     | Deployment/team-a/good             | Pass |
| 2  | require-probes              | Deployment/team-a/good             | Pass |
| 3  | disallow-root               | Deployment/team-a/good             | Pass |
| 4  | restrict-image-registries   | Deployment/team-a/good             | Pass |
| 5  | require-labels              | Deployment/team-a/good             | Pass |
| 6  | require-requests-limits     | Deployment/team-a/no-resources     | Pass |   ← 預期 fail，實際 fail
| 7  | require-requests-limits     | Deployment/team-a/cpu-only         | Pass |
| 8  | require-probes              | Deployment/team-a/no-probes        | Pass |
| 9  | disallow-root               | Deployment/team-a/runs-as-root     | Pass |
| 10 | disallow-root               | Deployment/team-a/privileged       | Pass |
| 11 | restrict-image-registries   | Deployment/team-a/dockerhub-latest | Pass |
| 12 | restrict-image-registries   | Deployment/team-a/untagged         | Pass |
| 13 | require-labels              | Deployment/team-a/no-team-label    | Pass |
| 14 | require-requests-limits     | Deployment/kube-system/platform-ns | Pass |   ← 預期 skip
| 15 | generate-namespace-defaults | /default-quota                     | Pass |
| 16 | generate-namespace-defaults | /default-limits                    | Pass |

Test Summary: 16 tests passed and 0 tests failed
```

（`Pass` 的意思是「結果和預期一致」，所以預期被擋的部署也顯示 Pass。）

開發者被擋時看到的訊息（`kyverno apply` 的輸出）：

```
policy require-requests-limits -> resource team-a/Deployment/cpu-only failed:
  every container needs resources.requests.cpu, resources.requests.memory and resources.limits.memory; missing in: api
policy restrict-image-registries -> resource team-a/Deployment/dockerhub-latest failed:
  images must come from: registry.internal.example/ quay.io/ ghcr.io/ docker.io/vllm/ public.ecr.aws/ (not allowed: nginx:latest)
policy restrict-image-registries -> resource team-a/Deployment/untagged failed:
  pin every image to a tag or digest; ':latest' and untagged images are not allowed
```

### 4.2 端對端（`make policy-kind`）

離線測試證明規則的邏輯對；端對端證明它在真的 API server 前面真的會擋。`policy/kyverno/e2e.sh`：

1. 用 Helm 裝 Kyverno，套用 6 條政策（Audit）。
2. 建立 `team-a` namespace，確認自動出現 `default-quota` 和 `default-limits`。
3. 把所有 ValidatingPolicy 改成 Deny。
4. 對每個測試部署做 `kubectl apply --dry-run=server`：**server-side dry run 會完整走過 admission webhook，但不會真的建立物件**。預期 2 個被接受（合規的、kube-system 的），8 個被拒絕。

每次只送一個物件，因為一個檔案裡有多個物件時，kubectl 的錯誤訊息不會告訴你是哪一個被拒絕。

本機需要 Docker、kind、helm：

```bash
make policy-kind        # 建立 kind 叢集 policy-lab，跑完整流程
make policy-kind-down   # 刪掉叢集
```

kubeconfig 寫在 `~/.kube/kind-policy-lab`，不會動到 AWS 叢集用的那份。

### 4.3 CI（`.github/workflows/policy.yml`）

改到 `policy/` 底下任何檔案時：

- **unit**：下載 Kyverno CLI v1.20.0，跑 `kyverno test`。
- **e2e**：unit 過了才跑；用 `helm/kind-action` 開一座 kind 叢集，跑 `e2e.sh`。

政策改壞了，PR 就過不了。這就是「policy as code」：規格有版本、有審查、有測試。

第一次執行結果（2026-12-04，[run #2](https://github.com/roseweigee/ai-inference-sre-lab/actions/runs/47151988995)）：unit 9 秒、e2e 1 分 53 秒，兩個都通過。

![GitHub Actions：policy workflow 的 unit 與 e2e 都通過](img/kyverno/ci-run-2.png)

兩個黃色警告是 `actions/checkout@v4`、`azure/setup-helm` 這些 action 仍以 Node.js 20 為目標，GitHub 改用 Node.js 24 執行時的提醒，不影響結果；等這些 action 發布新版再升級。

## 5. 在真實組織裡怎麼導入

直接開 Deny，第一天就會把所有團隊的部署擋掉。比較穩的順序：

1. **Audit 上線**，背景掃描產生 PolicyReport：`kubectl get policyreport -A`，看哪些團隊、哪些規則違規最多。
2. **公布規格和期限**，附上錯誤訊息裡已經寫好的修法。
3. **一條一條改成 Deny**，從爭議最小的開始（例如 `:latest`、privileged），requests/limits 這種需要每個團隊估算的放最後。
4. **例外走正式流程**：確實需要特權的元件（例如 CNI、監控的 node-exporter），用 PolicyException 明確列出，而不是把整條規則關掉。
5. **namespace 預設值（GeneratingPolicy）可以第一天就開**：它只影響新建的 namespace，不會擋任何東西。

## 6. 面試時怎麼講（30 秒版）

> 「我在仁寶救一座 K8s 平台時，24 項驗收大多是規格沒被遵守：沒 probe、沒 limits、沒 quota。修完之後我把這些規格寫成 Kyverno 政策：不合規的部署在 apply 那一刻就被 admission webhook 拒絕，錯誤訊息直接說缺什麼；新 namespace 自動帶 quota。政策用 Kyverno CLI 離線測試、在 kind 上做端對端，放進 CI。另外我刻意不強制 CPU limit，因為我量過 CFS 配額和執行緒數不對齊時，throttling 可以到 98%。」

可能被追問：

- **Kyverno 和 OPA Gatekeeper 差在哪？** Gatekeeper 用 Rego 語言；Kyverno 用 Kubernetes 風格的 YAML 加上 CEL，還能 mutate 和 generate（例如這裡自動建 quota）。
- **和 Kubernetes 內建的 ValidatingAdmissionPolicy 差在哪？** 兩者都用 CEL；Kyverno 另外有背景掃描、PolicyReport、generate 和 CLI 測試工具。
- **Kyverno 掛了會怎樣？** webhook 的 failurePolicy 決定：Fail 會擋住所有部署，Ignore 會讓檢查失效。正式環境要讓 Kyverno 有多副本，並把它自己的 namespace 排除在檢查之外。

## 7. 限制與下一步

- **三層驗證都已實際跑過**：離線測試在本機 Mac 上 16/16 通過（Kyverno CLI 1.20.0）；端對端在本機 kind 上通過；GitHub Actions 的 unit + e2e 通過（§4.3）。
- **端對端第一次在本機 kind 上跑（2026-12-03 21:31）**：namespace 預設值有產生，2 個部署被接受、8 個被拒絕，`all checks passed`。
- **那次結果裡有一個是假的「通過」**：`privileged` 那個測試部署同時設了 `privileged: true` 和 `allowPrivilegeEscalation: false`，這個組合 Kubernetes API server 自己就不接受（`The Deployment "privileged" is invalid`），根本還沒輪到 Kyverno。腳本只檢查「有沒有被拒絕」，所以沒發現。已修正兩處：測試部署改成只設 `privileged: true`；腳本改成被拒絕的原因必須是 `Policy ...`（來自 Kyverno），不是任何錯誤都算。修正後在 2026-12-04 00:21 重跑：10 個部署全部符合預期，8 個被拒絕的原因都是 `Policy ...`（Kyverno）。`privileged` 現在被 `disallow-root` 擋下，觸發的是 `allowPrivilegeEscalation` 那一條：Kubernetes 不允許 privileged 容器同時設 `allowPrivilegeEscalation: false`，所以 privileged 容器一定會先違反這一條，「不能 privileged」那條檢查實際上是第二道防線。
- Helm chart 版本沒有固定（`KYVERNO_CHART_VERSION` 可以指定）；政策用的是 `policies.kyverno.io/v1`，Kyverno 1.17 之後的版本都支援。
- registry 允許清單是 lab 用的；在銀行會是唯一一個內部 registry。
- 下一步：在 lab 的 k3s 上以 Audit 模式跑一次，看現有的 vLLM、監控元件有多少違規，寫成 PolicyReport 的實例；加一條 ImageValidatingPolicy 驗證 image 簽章。
