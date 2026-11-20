# ai-inference-sre-lab

An end-to-end SRE lab for running LLM inference on Kubernetes on AMD EPYC nodes:
**provision → serve → observe → tune → break & recover.**

> Status: work in progress (self-study lab). Each layer is checked off only after it has actually run.

## Architecture

```
            ┌─────────────────────────── GCP (Spot, AMD EPYC: C3D / N2D) ───────────────────────────┐
            │                                                                                        │
 Ansible ──►│  k3s server ───── k3s agent(s)                                                         │
 (control)  │      │                │                                                                │
            │      ▼                ▼                                                                │
            │  ┌────────── Kubernetes ──────────────────────────────────────────────────────────┐   │
            │  │  KServe (RawDeployment) ─► vLLM (CPU backend, OpenAI-compatible API, API key)   │   │
            │  │  Vault ─► (Ansible lookup) ─► K8s Secret: vLLM API key                          │   │
            │  │  kube-prometheus-stack (Prometheus + Grafana) + Loki + node-exporter            │   │
            │  └────────────────────────────────────────────────────────────────────────────────┘   │
            │                                                                                        │
            │  bench/: load generator ─► latency / tokens/s CSV   +   perf / AMD uProf on the node   │
            │  chaos/: OOM + CrashLoop drills ─► runbooks + postmortems                              │
            └────────────────────────────────────────────────────────────────────────────────────────┘
```

## Layers

| # | Layer | What it proves | Path |
|---|-------|----------------|------|
| 1 | Provisioning & node lifecycle | Ansible-driven cluster build, node join, rolling upgrade, drain & decommission | `infra/`, `ansible/` |
| 2 | Inference serving | vLLM on KServe, API-key auth with the secret sourced from Vault | `k8s/kserve/`, `k8s/vault/` |
| 3 | Observability | Prometheus/Grafana/Loki, vLLM metrics (latency, tokens/s, queue depth), node metrics | `k8s/observability/` |
| 4 | Performance tuning (AMD EPYC) | Load tests + perf / AMD uProf; NUMA, CPU pinning and thread-count comparisons | `bench/` |
| 5 | Incident drills | Reproducible OOM / CrashLoop failures with runbooks and postmortems | `chaos/` |

## Quick start

```bash
# 0. Prereqs on your laptop: gcloud, ansible-core >= 2.15, kubectl, helm, python3
pip install -r bench/requirements.txt
ansible-galaxy collection install -r ansible/requirements.yml

# 1. Create Spot EPYC VMs (edit variables at the top first)
./infra/gcp-create.sh

# 2. Fill the inventory with the printed IPs
cp ansible/inventory/hosts.ini.example ansible/inventory/hosts.ini

# 3. Build the cluster and deploy the stack
make cluster        # k3s server + agents
make kubeconfig     # fetch kubeconfig to ./kubeconfig
make stack          # observability + vault + kserve + vLLM

# 4. Benchmark & profile
make bench
make profile

# 5. Drills
make drill-oom

# Always tear down when done (Spot VMs still cost money)
./infra/gcp-destroy.sh
```

## Phase 2: GPU node (NVIDIA L4)

Added after GPU quota is approved; the CPU path above keeps working unchanged.

```
GCP ─► VM g2-standard-8 (1x L4) ─► joins k3s as a worker ─► label accelerator=nvidia-l4 + taint nvidia.com/gpu
                                                          └─► NVIDIA GPU operator: driver, toolkit, device plugin, DCGM exporter
                                                          └─► vLLM pod requests nvidia.com/gpu: 1
```

```bash
./infra/gcp-create-gpu.sh          # check quota first (see script header)
# add the VM under [gpu_agents] in the inventory
make cluster                        # joins the new node (idempotent for existing ones)
make gpu-node                       # label/taint + GPU operator + wait for nvidia.com/gpu
make gpu-smoke                      # nvidia-smi inside a pod
make gpu-serve                      # vLLM on GPU, next to the CPU service
make drill-gpu-pending              # Pending drill → chaos/runbooks/RUNBOOK-GPU-PENDING.md
```

GPU panels: `DCGM_FI_DEV_GPU_UTIL`, `DCGM_FI_DEV_FB_USED`, `DCGM_FI_DEV_GPU_TEMP`.
The benchmark script runs unchanged against `vllm-gpu-predictor`, giving a CPU vs GPU comparison on the same model family.

## Key PromQL (Grafana panels)

| Panel | Query |
|-------|-------|
| Requests running / waiting | `vllm:num_requests_running`, `vllm:num_requests_waiting` |
| E2E latency p95 | `histogram_quantile(0.95, sum(rate(vllm:e2e_request_latency_seconds_bucket[5m])) by (le))` |
| Generation throughput | `rate(vllm:generation_tokens_total[1m])` |
| Node CPU | `1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m]))` |
| Pod OOM kills | `kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}` |

> Metric names depend on the vLLM version — confirm with `curl <svc>/metrics`.

## Known limitations

- Phase 1 is CPU inference only; Phase 2 adds a single L4 GPU node. The goal is the SRE workflow, not raw throughput.
- Cloud VMs may not expose all hardware performance counters; `bench/perf/check-counters.sh` checks what is available
  before any profiling claims are made. Results that rely on unavailable counters are not reported.
- Vault runs in dev mode for the lab — not a production setup.

## Results

_To be filled in from real runs: benchmark tables, Grafana screenshots, postmortems._
