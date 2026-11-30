# ai-inference-sre-lab — Technical Documentation

[繁體中文](TECHNICAL.zh-TW.md) · Last updated: 2026-11-30 · Author: Rhosyn Wei

An LLM inference platform built from scratch on AMD EPYC machines in GCP: an Ansible-provisioned cluster, vLLM served through KServe, API keys managed in Vault, Prometheus/Grafana/Loki for observability, and load tests to find the capacity ceiling. On top of that: alert rules and an SLO, and two real failure drills (OOM and node failure) handled by runbook and written up as postmortems. Ten real issues came up during the build; each is documented with its root cause and fix.

## Contents

1. [Purpose](#1-purpose)
2. [Architecture](#2-architecture)
3. [Environment and versions](#3-environment-and-versions)
4. [Build steps](#4-build-steps)
5. [Verification](#5-verification)
6. [Load testing and capacity analysis](#6-load-testing-and-capacity-analysis)
7. [Troubleshooting log](#7-troubleshooting-log)
8. [SRE operations: alerting, SLO and failure drills](#8-sre-operations-alerting-slo-and-failure-drills)
9. [Known limitations and roadmap](#9-known-limitations-and-roadmap)

---

## 1. Purpose

This lab exists to show, with a system that actually runs, the hands-on skills SRE, platform engineering and AI infrastructure roles need: not just installing components, but operating, measuring and debugging them.

### Why

I have 2+ years building and operating Red Hat OpenShift / Kubernetes for banks (7 air-gapped clusters) on top of 8 years of Java backend development. Measured against SRE and AI infrastructure roles, a few gaps were never part of that work:

- **Operating AI inference services**: how a model goes live, how it is monitored, where its capacity ceiling is
- **Node lifecycle as code**: provisioning, joining, upgrading and decommissioning with Ansible
- **Performance analysis**: finding the bottleneck from data rather than guessing
- **Public cloud**: every bank project I worked on was on-premises

### What it demonstrates

| Skill | How this lab shows it |
| --- | --- |
| Infrastructure automation | Ansible builds the k3s cluster from scratch; playbooks are safe to re-run |
| AI inference serving | vLLM served through KServe with an OpenAI-compatible API |
| Security and secrets | The API key lives in Vault and is synced to a Kubernetes Secret by Ansible; requests without the key get 401 |
| Observability | Prometheus, Grafana and Loki collect both node metrics and vLLM application metrics |
| Capacity planning | Load tests from 1 to 32 concurrent requests locate the throughput ceiling and the latency knee |
| Troubleshooting | 10 real issues, each with symptom, root cause, investigation and fix (section 7) |
| Incident response | Alerts and an SLO error budget; OOM and node-failure drills handled by runbook, with postmortems (section 8) |

### Scope

- Done: stages 1 to 5 (provisioning, serving, observability, load testing) and the SRE layer (alerts and SLO, control-plane isolation, an infra node, OOM and node-failure drills)
- Not yet: SLO burn-rate drill, CPU-pinning experiments, perf / AMD uProf profiling, GPU node (section 9)
- This is a self-study lab, not production: Vault runs in dev mode and the cluster has a single control plane

---

## 2. Architecture

Everything runs inside one k3s cluster. The laptop only issues commands and drives load tests; no service is exposed publicly.

```mermaid
flowchart LR
  subgraph mac["Laptop (macOS)"]
    LT["loadtest.py<br/>1 to 32 concurrent"]
    AN["Ansible<br/>build k3s, sync key"]
    KH["kubectl / Helm<br/>deploy platform"]
  end
  subgraph k3s["k3s cluster (GCP, 2 × AMD EPYC)"]
    V["Vault (dev)<br/>source of truth for the key"] --> S["K8s Secret<br/>vllm-api-key"]
    S --> L["vLLM<br/>Qwen2.5-0.5B, created by KServe"]
    P["Prometheus<br/>vLLM + node metrics"] -->|scrape /metrics| L
    LK["Loki + Promtail<br/>pod logs"] --> G["Grafana<br/>dashboards"]
    P --> G
  end
  LT -->|port-forward 18080 + Bearer key| L
  AN --> V
  KH --> k3s
```

- **Key path**: Ansible generates the API key in Vault, reads it back and writes a Kubernetes Secret; vLLM reads the key from the Secret. A brief Vault outage does not affect a running vLLM.
- **Serving**: KServe in RawDeployment mode creates a plain Deployment and Service, with no Knative or Istio.
- **Node roles**: `k3s-server` is the control plane and also the infra node (monitoring); it is tainted so workloads such as vLLM stay off it. `k3s-agent-1` is the worker and runs vLLM (see 8.2).
- **Observability**: Prometheus scrapes vLLM's `/metrics` through a PodMonitor and node metrics from node-exporter; Promtail ships pod logs to Loki; Grafana queries both.
- **Access**: Grafana, vLLM and Vault are reached only through `kubectl port-forward`; the firewall opens SSH (22) and the API server (6443) to the laptop's IP only.

### Repository layout

| Path | Contents |
| --- | --- |
| `infra/` | Scripts to create and delete GCP Spot VMs and firewall rules (GPU variant included) |
| `ansible/playbooks/` | `site.yml` builds the cluster, `deploy-stack.yml` deploys the platform, `vault-secret.yml` syncs the key, `upgrade.yml` / `decommission.yml` handle node lifecycle, `profile.yml` profiles a node |
| `k8s/` | InferenceService, PodMonitor, Helm values (monitoring, Loki, Vault, GPU operator) |
| `bench/` | Load-test script, pinning experiments, perf / uProf scripts, result CSVs |
| `chaos/` | Failure scenarios, runbooks, postmortem template |
| `docs/` | This document, evidence (`evidence/`), screenshots (`img/`) |
| `Makefile` | Shortcuts: `cluster`, `stack`, `bench`, `profile`, `drill-oom`, `upgrade` and more |

---

## 3. Environment and versions

Two GCP Spot VMs (4 physical cores / 8 vCPUs and 31 GiB each) form the k3s cluster, deployed remotely from a Mac with Ansible and Helm.

### Infrastructure

| Item | Value |
| --- | --- |
| Cloud | GCP, zone `asia-east1-b` (Taiwan) |
| Machine type | `c3d-standard-8` × 2, Spot, deleted on preemption |
| CPU | AMD EPYC 9B14 (Genoa), 1 socket, 4 physical cores, 2 threads per core = 8 vCPUs |
| Memory | 31.3 GiB allocatable |
| Disk | 60 GB |
| OS | Ubuntu 24.04 LTS (Python 3.12) |
| Nodes | `k3s-server` (10.140.0.2, control plane), `k3s-agent-1` (10.140.0.3) |

### Platform components

| Component | Version | Notes |
| --- | --- | --- |
| k3s | v1.30.6+k3s1 | Built-in traefik disabled |
| kube-prometheus-stack | chart 93.4.1 (operator v0.95.2) | Prometheus, Alertmanager, Grafana, node-exporter |
| Loki | chart 7.7.0 (Loki 3.6.20) | SingleBinary mode, filesystem storage |
| Promtail | chart 6.17.1 (3.5.1) | Pod log shipping |
| Vault | chart 0.34.1 (Vault 2.0.4) | Dev mode, lab only |
| cert-manager | v1.16.2 | Certificates for KServe webhooks |
| KServe | v0.14.1 | RawDeployment mode, ModelMesh disabled |

### Inference service

| Item | Setting |
| --- | --- |
| Image | `vllm/vllm-openai-cpu:v0.24.0-x86_64` (official x86 CPU build, needs AVX-512) |
| Model | `Qwen/Qwen2.5-0.5B-Instruct` (0.92 GiB of weights), `max-model-len` 2048 |
| Resources | requests 4 CPU / 8 GiB, limits 6 CPU / 12 GiB |
| KV cache | `VLLM_CPU_KVCACHE_SPACE=4` (GiB) |
| Thread binding | `VLLM_CPU_OMP_THREADS_BIND=auto` |
| Shared memory | `/dev/shm` mounted as a 2 GiB memory-backed emptyDir |
| Auth | `--api-key`, read from Secret `vllm-api-key` (synced from Vault) |

### Local tools

macOS, gcloud CLI, Ansible (Homebrew ansible 15.0.0, ansible-core 2.22), kubectl, Helm, a Python virtualenv (httpx, for load tests).

---

## 4. Build steps

The whole environment can be rebuilt from nothing in about an hour: a script creates the VMs, Ansible builds the cluster and deploys the stack, and every stage has a clear acceptance check.

### Stage 0: laptop and GCP setup

```bash
brew install --cask google-cloud-sdk
brew install ansible kubectl helm
ls ~/.ssh/id_ed25519.pub || ssh-keygen -t ed25519

gcloud auth login
gcloud projects create <globally-unique-project-id> --name="rhosyn-sre-lab"
gcloud config set project <globally-unique-project-id>
gcloud billing accounts list
gcloud billing projects link <globally-unique-project-id> --billing-account=<ACCOUNT_ID>
gcloud services enable compute.googleapis.com

ansible-galaxy collection install -r ansible/requirements.yml
```

**Check**: `gcloud projects list` shows the project and the Compute Engine API is enabled. Set a monthly budget alert in Billing.

### Stage 1: create the VMs

```bash
gcloud compute machine-types list --filter="name=c3d-standard-8" \
  --zones=asia-east1-a,asia-east1-b,asia-east1-c
./infra/gcp-create.sh
```

The script creates two Spot VMs, an internal firewall rule between them, and a rule that opens SSH (22) and the API server (6443) to the laptop's IP only, then prints external and internal IPs.

**Check**: both VMs have IPs.

### Stage 2: Ansible connectivity

Fill the IPs into `ansible/inventory/hosts.ini`:

```ini
[server]
k3s-server ansible_host=<external IP> private_ip=10.140.0.2

[agents]
k3s-agent-1 ansible_host=<external IP> private_ip=10.140.0.3
```

```bash
ANSIBLE_CONFIG=ansible/ansible.cfg ansible -i ansible/inventory/hosts.ini k3s -m ping
```

**Check**: both hosts answer `"ping": "pong"`.

### Stage 3: build the k3s cluster

```bash
make cluster      # base packages → swap off → k3s server → read token → agent joins → wait for Ready
make kubeconfig   # fetch kubeconfig and point it at the external IP
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide
```

**Check**: both nodes are `Ready`.

### Stage 4: deploy the platform and the inference service

```bash
make stack
```

In order:

1. kube-prometheus-stack → Loki → Promtail (observability)
2. Vault (dev mode)
3. cert-manager → KServe CRDs → KServe controller (RawDeployment, retried automatically on failure)
4. `vault-secret.yml`: port-forward Vault → if no key exists, write a random 40-character key → read it back over the Vault HTTP API → create the Kubernetes Secret
5. Apply the vLLM InferenceService and PodMonitor, wait for Ready (up to 15 minutes)

**Check**:

```bash
helm list -A                      # all 7 releases deployed
kubectl -n llm get pods,isvc      # vllm-cpu READY True, pod 1/1 Running
kubectl -n llm get secret vllm-api-key
```

On first start vLLM pulls a 1.75 GB image (about 37 s) and 0.92 GiB of model weights (about 16 s), then spends 1 to 3 minutes compiling and warming up (`Warming up model for the compilation`). It is ready once the log shows `Application startup complete.`

### Stage 5: verification and load testing

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r bench/requirements.txt

kubectl -n llm port-forward svc/vllm-cpu-predictor 18080:80 >/dev/null 2>&1 &
export VLLM_URL=http://127.0.0.1:18080
export VLLM_API_KEY=$(kubectl -n llm get secret vllm-api-key -o jsonpath='{.data.api-key}' | base64 -d)

curl -s -o /dev/null -w "%{http_code}\n" $VLLM_URL/v1/models                    # expect 401
curl -s $VLLM_URL/v1/models -H "Authorization: Bearer $VLLM_API_KEY"            # expect the model name

make bench                                                                       # concurrency 1, 2, 4, 8
python3 bench/loadtest.py --concurrency 16,32 --requests 64 --out bench/results/baseline.csv
```

**Check**: 401 without the key, `Qwen/Qwen2.5-0.5B-Instruct` with it, zero errors in the load test.

### Teardown

```bash
./infra/gcp-destroy.sh    # delete VMs and firewall rules to stop billing
```

---

## 5. Verification

The key path (Vault → Ansible → Kubernetes Secret → vLLM), application metrics and node metrics are all verified.

### 5.1 API key check

| Request | Result | Meaning |
| --- | --- | --- |
| `GET /v1/models` without a key | `401` | vLLM enforces the API key |
| `GET /v1/models` with the key from the Secret | `200`, model `Qwen/Qwen2.5-0.5B-Instruct` | The Vault-generated key reached vLLM |

The first run of this check returned a false pass; see issue 9 in section 7.

### 5.2 Image and model download

On the Node Exporter dashboard, network receive peaks near 200 Mb/s and disk writes near 80 MB/s at 09:40 UTC: the vLLM image and model weights being downloaded. Both return to near zero afterwards.

![Node Exporter: disk and network spike](img/04-node-disk-network.png)

### 5.3 Resources at vLLM startup

At the same moment CPU spikes briefly (model compilation and warm-up), and memory (mostly page cache) rises from about 4 GiB to about 20 GiB, then holds flat.

![Node Exporter: vLLM startup](img/04-node-startup.png)

### 5.4 vLLM metrics in Prometheus

In Grafana Explore, `vllm:num_requests_running` and `rate(vllm:generation_tokens_total[1m])` both return series; the label `job="llm/vllm"` shows they come through the PodMonitor.

![Grafana Explore: vLLM metrics](img/04-vllm-metrics-scraped.png)

### 5.5 CPU and memory under load

Under load the vLLM pod's CPU climbs from near zero to 4.00 cores and holds there, while its memory does not move from about 7.5 GiB. The bottleneck is CPU, not memory.

![k3s-server: CPU and memory under load](img/05-node-pods-under-load.png)

| Pod | CPU usage | Requests | Requests % | Limits | Limits % |
| --- | --- | --- | --- | --- | --- |
| `vllm-cpu-predictor-78449c779f-md8xd` | 4.00 | 4 | 100% | 6 | 66.7% |

![CPU Quota](img/05-cpu-quota-under-load.png)

---

## 6. Load testing and capacity analysis

One replica tops out at about 290 tokens/s. Up to 4 concurrent requests the speed-up is nearly free; beyond 16, extra requests just queue. All 352 requests completed with zero errors.

| Concurrency | p50 latency (s) | p95 latency (s) | Tokens/s | Requests/s |
| --- | --- | --- | --- | --- |
| 1 | 4.514 | 4.648 | 28.09 | 0.219 |
| 2 | 4.665 | 4.753 | 54.73 | 0.428 |
| 4 | 4.755 | 4.833 | 107.5 | 0.84 |
| 8 | 5.653 | 5.797 | 180.52 | 1.41 |
| 16 | 7.919 | 8.004 | 258.18 | 2.017 |
| 32 | 14.111 | 14.152 | 289.77 | 2.264 |

### vLLM's own metrics during the test

Over the same window, Grafana Explore shows the metrics vLLM itself reports, which cross-check the load-test script:

- Green, `vllm:num_requests_running`: requests in flight. About 32 at the 18:14 peak and about 8 during the 18:18 rerun, matching the configured concurrency.
- Yellow, `rate(vllm:generation_tokens_total[1m])`: tokens generated per second. From 18:06 to 18:12 it steps up with concurrency 1 → 2 → 4 → 8 (about 28 → 55 → 110 → 150), then reaches about 270 at concurrency 16 / 32, close to the 290 ceiling the script measured.
- The yellow peaks sit slightly below the script's numbers because `rate(...[1m])` is a one-minute average and each run was shorter than a minute, so peaks get smoothed.

![Grafana Explore: vLLM requests in flight and token rate during the load test](img/06-vllm-metrics-during-bench.png)

### Method

- Tool: `bench/loadtest.py` (Python asyncio + httpx) against the OpenAI-compatible `/v1/completions`
- Requests: fixed prompt, `max_tokens=128`, `temperature=0`, so every request does the same work
- Runs: 40 requests each at concurrency 1, 2, 4 and 8; 64 requests each at 16 and 32
- Recorded: p50 / p95 latency, tokens/s, requests/s and errors, written to CSV

### Marginal gain per doubling of concurrency

| Change | Throughput | p50 latency | Reading |
| --- | --- | --- | --- |
| 1 → 2 | ×1.95 | +3% | Near-linear |
| 2 → 4 | ×1.96 | +2% | Near-linear |
| 4 → 8 | ×1.68 | +19% | Starting to cost |
| 8 → 16 | ×1.43 | +40% | Cost rising fast |
| 16 → 32 | ×1.12 | +78% | Saturated: extra requests queue |

Between 1 and 4 concurrent requests, vLLM's continuous batching merges requests into one batch: throughput doubles while each request waits about as long as before. At every level p95 is within 0.04 to 0.15 s of p50, so there is no long tail.

### Reproducibility

A rerun at concurrency 8 with 80 requests (label `capture`) gave 181.15 tokens/s and p50 5.656 s, against the baseline's 180.52 tokens/s and 5.653 s: under 0.5% apart.

### Why CPU stops at 4 cores

Under load vLLM used exactly 4.00 cores: all of its requests (4) but only 66.7% of its limits (6). The hypothesis is that vLLM's `auto` binding places OpenMP threads on physical cores only. `lscpu` confirms the machine has exactly 4 physical cores:

```text
Model name:          AMD EPYC 9B14
Thread(s) per core:  2
Core(s) per socket:  4
Socket(s):           1
```

Next, `bench/experiments.sh` will compare `auto`, `0-3` and `0-7` (including SMT threads) to measure whether hyper-threads help or hurt throughput.

### Capacity guidance

- SLO p95 < 5 s: one replica handles at most 4 concurrent requests (p95 4.83 s; concurrency 8 is already 5.80 s)
- p95 of about 8 s acceptable: about 16 concurrent requests (p95 8.00 s)
- Beyond that, scale out with replicas rather than pushing more traffic into one. Memory is not the bottleneck, so more memory would not help.

---

## 7. Troubleshooting log

The first build on real machines hit 10 issues. In 4 of them the first hypothesis was wrong, and the root cause was found only by narrowing the search with evidence.

### Summary

| # | Issue | Root cause | Fix |
| --- | --- | --- | --- |
| 1 | Enabling the Compute API returned PERMISSION_DENIED | The project was never created (IDs are globally unique) | Use a unique project ID |
| 2 | Ansible: `hostname contains invalid characters` | Inventory still had placeholders; zsh does not treat `#` as a comment | Fill in real IPs; don't paste comments |
| 3 | New ansible-core rejects `stdout_callback = yaml` | The yaml callback was removed | Use `callback_result_format = yaml` |
| 4 | KServe install failed: `unable to parse bytes as PEM block` | ModelMesh webhook CA not injected yet | Add retries (only half a fix) |
| 5 | All 5 retries failed | Helm server-side apply and cert-manager both claim `caBundle` | Disable the unused ModelMesh |
| 6 | The same setting appeared twice in the playbook | A non-idempotent edit command ran twice | Remove the duplicate |
| 7 | Reading Vault failed: `hvac` missing | Homebrew's Ansible environment could not install packages | Call the Vault HTTP API instead |
| 8 | vLLM CrashLoopBackOff | `VLLM_CPU_OMP_THREADS_BIND="all"` is not a valid value | Use `auto` |
| 9 | A request without a key returned 200 | Port 8080 on the laptop was taken; traffic hit another service | Use `127.0.0.1:18080` |
| 10 | The inference pod landed on the control-plane node | k3s does not taint the server node by default | ✅ Fixed: taint added, monitoring pinned to the infra node |

### Issue 1: the GCP project was never created

- **Symptom**: `gcloud services enable compute.googleapis.com` returned `PERMISSION_DENIED: Project 'rhosyn-sre-lab' not found`.
- **Investigation**: `gcloud projects list` did not include it.
- **Root cause**: GCP project IDs are globally unique; creating `rhosyn-sre-lab` had failed and the error went unnoticed.
- **Fix**: use `rhosyn-sre-lab-2611`, confirm it with `gcloud projects list`, then link billing and enable the API.
- **Lesson**: verify each step's result instead of assuming the previous one succeeded.

### Issue 2: inventory placeholders and zsh comments

- **Symptom**: `zsh: no such file or directory: ...`, then Ansible reported `Failed to connect to the host via ssh: hostname contains invalid characters`.
- **Root cause**: two problems at once. macOS zsh does not support interactive `#` comments by default, so `<...>` in a pasted comment was parsed as a redirect; and `hosts.ini` still held `<SERVER_PUBLIC_IP>` placeholders.
- **Fix**: read external and internal IPs from `gcloud compute instances list` and write the inventory in one heredoc.

### Issue 3: the yaml callback is gone from new ansible-core (fixed before it bit)

- **Found**: the ping warning showed ansible-core 2.22. `stdout_callback = yaml` relies on the removed community.general yaml callback and would fail playbook runs; the ad-hoc ping happened not to read that setting.
- **Fix**: before `make cluster`, switch to the built-in `callback_result_format = yaml` and add `interpreter_python = auto_silent` to quiet the interpreter warning.

### Issue 4: KServe install failed — ModelMesh webhook certificate timing

- **Symptom**: `make stack` failed at the KServe controller step; all 14 ClusterServingRuntimes returned `failed calling webhook "servingruntime.modelmesh-webhook-server.default": ... unable to load root certificates: unable to parse bytes as PEM block`.
- **Hypothesis**: the webhook needs cert-manager's cainjector to write the CA into `caBundle` first; Helm created the ClusterServingRuntimes in the same install, before the CA was there.
- **First fix**: add `retries: 5`, `delay: 20`, `until: kserve_install is succeeded` to the playbook task.
- **Result**: still failing; see issue 5.

### Issue 5: retries could never succeed — a server-side apply field conflict

- **Symptom**: all 5 retries failed, yet the webhook's `caBundle` was 1720 characters and decoded to a valid `-----BEGIN CERTIFICATE-----`.
- **Investigation**: `helm -n kserve history kserve` showed each revision's failure. Revision 1 was the PEM error; revisions 2 to 7 were all a different error:

```text
conflict occurred while applying object /modelmesh-servingruntime.serving.kserve.io ...
Apply failed with 1 conflict: conflict with "cert-manager-cainjector" ... .clientConfig.caBundle
```

- **Root cause**: Helm uses server-side apply, where every field has an owner. Once cainjector wrote `caBundle` it owned that field, and every Helm retry tried to overwrite it, which the API server refused. The first failure was timing; every later one was a design conflict that no number of retries could fix.
- **Fix**: this lab uses RawDeployment with a custom vLLM container and never needs ModelMesh. `helm uninstall kserve`, delete the leftover `modelmesh-servingruntime.serving.kserve.io` webhook, set `kserve.modelmesh.enabled: false`, reinstall: success on the first try.
- **Lesson**: the first hypothesis was only half right. When retries don't help, read each failure's actual message; a changed error means a changed problem. And don't install components you don't use: fewer parts, fewer failure points.

### Issue 6: a non-idempotent edit command

- **Symptom**: a `perl -0pi` insert of `modelmesh: enabled: false` into the playbook produced two copies.
- **Root cause**: the command inserts after a matching line, so running it twice inserts twice.
- **Fix**: collapse the two copies with a `{2}` match and confirm with `grep -n -B3 -A3`.
- **Lesson**: automation must be idempotent, which is the reason to use Ansible instead of ad-hoc commands.

### Issue 7: Homebrew's Ansible lacks `hvac` and can't install it

- **Symptom**: `community.hashi_vault.vault_kv2_get` failed with `Failed to import the required Python library (hvac) on Mac's Python /opt/homebrew/Cellar/ansible/15.0.0/libexec/bin/python`.
- **Attempts**: that environment has no `pip` command; `python -m pip install hvac` failed with `OSError: No package metadata was found` because the Homebrew environment's package metadata was broken.
- **Fix**: rather than repair Homebrew's environment, read the key with `ansible.builtin.uri` straight from the Vault KV v2 HTTP API (`GET /v1/secret/data/vllm`, field `json.data.data.api_key`). Writes already worked that way, so reads and writes are now consistent and one dependency is gone.
- **Lesson**: an environment problem doesn't always need an environment fix; removing the dependency can be more robust.

### Issue 8: vLLM CrashLoopBackOff — invalid thread-binding value

- **Symptom**: the pod kept restarting with `connection refused` on its readiness probe; the outermost log said only `RuntimeError: Engine core initialization failed. See root cause above.`
- **First hypothesis**: `/dev/shm` too small (64 MB default). Added a 2 GiB shm mount, which vLLM's CPU mode needs anyway.
- **Investigation**: `grep "EngineCore"` found nothing, so filter for error keywords instead:

```bash
kubectl -n llm logs -l serving.kserve.io/inferenceservice=vllm-cpu --previous --tail=400 \
  | grep -iE "error|exception|shm|memory|killed" | grep -v 'File "' | head -30
```

which surfaced the real line:

```text
(EngineCore pid=65) ERROR ... ValueError: invalid literal for int() with base 10: 'all'
```

- **Root cause**: `VLLM_CPU_OMP_THREADS_BIND="all"` is not valid in v0.24; it accepts `auto` or a core range such as `0-5`.
- **Fix**: set it to `auto` and `kubectl apply`; the new pod reached `1/1 Running` after 2 min 41 s and the old one was removed.
- **Lesson**: for multi-process services, filter logs down to the sub-process's ERROR lines first; the outermost error is only the consequence.

### Issue 9: a port collision sent traffic to the wrong service

- **Symptom**: a request without a key returned `200`, with model name `qwen` and path `/mnt/models`, neither of which matched the config. `Forwarding from 127.0.0.1:8080` printed after the curl output.
- **Investigation**:

```text
$ lsof -nP -iTCP:8080 -sTCP:LISTEN
kubectl  2348  ... IPv4 TCP 127.0.0.1:8080   ← the new forward, to GCP
java    13680  ... IPv6 TCP *:8080            ← another Java process on the laptop
kubectl 45256  ... IPv6 TCP [::1]:8080        ← a stale port-forward from an earlier kind lab
```

- **Root cause**: on macOS `localhost` resolves to IPv6 `::1` first, so requests went to the stale forward and the kind cluster's vLLM, which had no key set.
- **Fix**: kill the stale forward and use an explicit `127.0.0.1` with an unused port, 18080. Results were then correct: 401 without the key, `Qwen/Qwen2.5-0.5B-Instruct` with it.
- **Lesson**: looking successful is not the same as being successful. The negative test, "no key must return 401", is what exposed the problem.

### Issue 10: the inference pod landed on the control-plane node (fixed)

- **Found**: Grafana showed no vLLM on `k3s-agent-1`; `kubectl -n llm get pods -o wide` placed the new pod on `k3s-server` (the first pod was on the agent; the rebuild moved it).
- **Risk**: under load vLLM used 4 cores on the same machine as the API server. In production, inference traffic would slow down the whole cluster's control plane.
- **Root cause**: k3s does not taint the server node by default.
- **Fix**: Ansible adds `node-role.kubernetes.io/control-plane=:NoSchedule` to the control plane at cluster build (selected by label, since k3s node names on GCP are FQDNs), and vLLM is restarted so it lands on the agent. Monitoring was later pinned to the control plane, making it the infra node (see 8.2).

### Smaller issues

- **`helm list -A` was empty**: a new terminal had no `export KUBECONFIG`, so helm didn't know which cluster to use. The Makefile sets it, so `make stack` itself was unaffected.
- **Load-test script lacked `httpx`**: a project-local `.venv` avoids touching system Python.
- **Wrong Grafana query mode**: pasting `rate(...)` into the Builder's Metric field treats it as a metric name; PromQL goes in Code mode.

## 8. SRE operations: alerting, SLO and failure drills

Once the platform ran, the next step was proving that when something breaks, it is seen, fixed and learned from: alert rules and an SLO, isolation changes in the architecture, then two deliberate failures handled by runbook and written up as postmortems.

### 8.1 Alerts and SLO

Rules live in `k8s/observability/alerts.yaml` (PrometheusRule `lab-alerts`).

**SLO**: 95% of requests complete in under 5 s (30-day window, 5% error budget). From the load test, one replica holds p95 at 4.83 s up to 4 concurrent requests, which meets the target.

| Alert | Condition | Severity |
| --- | --- | --- |
| `VLLMErrorBudgetFastBurn` | Error budget burning at 14.4× over both 1 h and 5 m windows | critical |
| `VLLMErrorBudgetSlowBurn` | Burning at 6× over both 6 h and 30 m windows | warning |
| `VLLMDown` | Prometheus cannot scrape vLLM for 2 minutes | critical |
| `VLLMRequestsQueueing` | Requests queued for 2 minutes (the replica is saturated) | warning |
| `PodOOMKilled` | Container OOM-killed and restarted within 10 minutes | critical |
| `NodeNotReady` | Node NotReady for 1 minute | critical |
| `PodPendingTooLong` | Pod Pending for 5 minutes (no node fits) | warning |

The burn-rate alerts use the multi-window method from the Google SRE Workbook: the long window confirms the problem is serious, the short one confirms it is still happening, so alerts stop once the service has recovered. Every alert carries a runbook path.

### 8.2 Architecture changes: isolation and an infra node

| Change | How | Why |
| --- | --- | --- |
| Inference off the control plane (fixes issue 10) | `NoSchedule` taint on the control plane, selected by label (k3s node names on GCP are FQDNs) | vLLM saturates 4 cores and must not compete with the API server |
| Monitoring pinned to the control plane (acting as infra node) | nodeSelector and toleration on Prometheus, Grafana, Alertmanager, kube-state-metrics and the operator | A pre-drill check found Prometheus and Grafana on the only worker: if it died, the monitoring meant to report it would die too |

Upstream Kubernetes has no built-in infra-node role (that is an OpenShift convention); the same idea is implemented here with labels, taints and tolerations. With only two machines, the control plane doubles as the infra node; production should have dedicated infra nodes.

![vLLM moved to the worker node](img/07-vllm-moved-to-agent.png)

### 8.3 Drill 1: memory limit too small (OOM)

A service with a 128Mi limit that actually needs 300MB was deployed.

| Measure | Result |
| --- | --- |
| Detection | ~1 minute, `PodOOMKilled` fired |
| Root cause | `Exit Code: 137`; 128Mi limit vs a 300M allocation |
| Fix | Limit set to 384Mi: measured usage plus ~25% headroom |
| Alert acknowledged → recovered | ~3 minutes |

![OOMKilled and CrashLoopBackOff cycling](img/08-oom-crashloop.png)

![PodOOMKilled firing](img/09-alert-oom-firing.png)

![After the fix: Running, 0 restarts, 300Mi used](img/10-oom-fixed.png)

**Learned**: there was only an "already OOM" alert, no early warning for memory near the limit; and the alert is keyed by pod name, so it resolves when the pod is replaced: a resolved alert is not proof the problem is solved. Full write-up: [postmortem](../chaos/postmortems/2026-11-30-oom-drill.en.md).

### 8.4 Drill 2: the only worker node fails

A Spot reclaim was simulated by stopping `k3s-agent-1`.

| Measure | Result |
| --- | --- |
| Outage | ~16 minutes |
| Detection | ~2 minutes, `NodeNotReady` and `VLLMDown` fired |
| Outage breakdown | Waiting for eviction 5.5 min (default 300 s) + nowhere to schedule 7 min + model cold start 3 min |
| Root cause | One worker, one replica; the only surviving node is the control plane, which refuses workloads |

![NodeNotReady firing](img/13-alerts-node-down.png)

The `FailedScheduling` message states the root cause directly:

```text
0/2 nodes are available: 1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: },
1 node(s) had untolerated taint {node.kubernetes.io/unreachable: }
```

![PodPendingTooLong: vLLM and cert-manager stuck together](img/14b-alert-pending-too-long.png)

**The drill surfaced 6 problems, 4 of them unexpected**:

| # | Finding | Improvement |
| --- | --- | --- |
| 1 | One worker, one replica, no redundancy | At least 2 workers, 2 vLLM replicas, a PodDisruptionBudget |
| 2 | **cert-manager also lived only on the worker** and got stuck Pending | Pin platform components to the infra node too |
| 3 | **Eviction waits 300 s by default** | `tolerationSeconds: 30` on vLLM |
| 4 | **Alert storm**: one root cause fired about 20 alerts | Alertmanager inhibition: while a node is down, suppress pod and target alerts from it |
| 5 | **The node came back under a different name** (FQDN → short name); the old Node object stayed NotReady, so the alert could not resolve and pods stayed Terminating | Pin the name with `--node-name` in Ansible; the runbook now includes a stale-node step |
| 6 | The external IP changed, breaking the Ansible inventory | Static IP or a dynamic inventory |

![Alert storm](img/13b-alert-storm.png)

![After the reboot, one machine shows up as two nodes](img/15a-stale-node.png)

**Why the old node was not cleaned up automatically (finding 5)**

- **Nothing deletes the old Node object**: managed Kubernetes such as GKE or EKS runs a cloud-controller-manager that asks the cloud provider whether the VM still exists and deletes the Node object if it does not. Self-hosted k3s has no such component, so Kubernetes only sees missed heartbeats. It cannot tell a temporary shutdown from a permanent loss, so it marks the node NotReady and keeps it.
- **Pods stuck in Terminating are a deliberate safety design**: a pod is only removed once the kubelet on its node confirms the containers have stopped. The old node no longer exists, so nobody can confirm and the pod stays stuck. Kubernetes would rather wait than risk two copies of the same pod running at once. This matters most for StatefulSets: two copies of vault-0 writing at the same time would corrupt data.
- **Handling**: once a person confirms the old machine is not coming back, `kubectl delete node` removes it and the pods bound to it are cleaned up. The root fix is pinning the node name with `--node-name` at install time.

Full timeline and action items: [postmortem](../chaos/postmortems/2026-11-30-node-down-drill.en.md).

### 8.5 What the drills taught

- **Make sure monitoring will not die with what it monitors**: this drill produced alerts only because monitoring was checked and moved beforehand.
- **Drills earn their keep by exposing dependencies nobody listed**: cert-manager, node naming and the alert storm were all outside the original expectations.
- **Pick a fix that does not create a new problem**: removing the control-plane taint would restore service at once but reintroduce issue 10. Bringing the node back, per the runbook, does not.

---

## 9. Known limitations and roadmap

### Known limitations

- **CPU inference only**: a 0.5B model on 4 physical cores. The numbers compare configurations; they don't represent production performance.
- **One control plane, one worker**: if `k3s-server` goes down the cluster can't be managed; if `k3s-agent-1` goes down inference is fully unavailable (about 16 minutes in the node-failure drill, see 8.4).
- **The control plane doubles as the infra node**: to save cost; production should have dedicated infra nodes.
- **Vault dev mode**: in-memory storage and a fixed root token; it only demonstrates the key flow.
- **Cloud VMs may hide hardware counters**: check with `bench/perf/check-counters.sh` before relying on perf / uProf events.
- **Spot VMs can be reclaimed at any time**: intentional, and material for failure drills.

### Roadmap

- [x] Taint the server node in Ansible (fixes issue 10)
- [x] Alert rules and SLO burn-rate alerts
- [x] Monitoring pinned to the infra node
- [x] OOM drill and postmortem
- [x] Node-failure drill and postmortem (the only worker stopped)
- [ ] SLO burn-rate drill: push concurrency up and verify the error-budget alerts
- [ ] Node-failure drill follow-ups: pin node names, `tolerationSeconds`, Alertmanager inhibition, platform components on the infra node
- [ ] CPU pinning experiments: `auto` (physical cores only) vs `0-7` (with SMT) vs `0-3`, comparing throughput and latency
- [ ] perf and AMD uProf profiling of hot functions under load
- [ ] More drills: stop the server, network partition, DNS failure
- [ ] Rolling upgrade and node decommission: `make upgrade`, `make decommission`
- [ ] Phase 2 GPU node (G2 / NVIDIA L4): GPU operator, DCGM metrics, CPU vs GPU benchmark
- [ ] Save Grafana dashboards as JSON in the repo and import them automatically after a rebuild
