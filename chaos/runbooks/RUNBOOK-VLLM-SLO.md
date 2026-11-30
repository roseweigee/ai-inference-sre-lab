# Runbook: vLLM latency SLO burning / requests queueing

**SLO:** 95% of requests complete in under 5 s (30-day window, error budget 5%).
**Alerts:** `VLLMErrorBudgetFastBurn` (critical), `VLLMErrorBudgetSlowBurn` (warning), `VLLMRequestsQueueing` (warning)

## 1. Confirm (≤ 2 min) — Grafana Explore
```promql
vllm:latency_p95_seconds:5m             # p95 latency now
sum(vllm:num_requests_running)          # in flight
sum(vllm:num_requests_waiting)          # queued: > 0 means the replica is saturated
rate(vllm:generation_tokens_total[1m])  # throughput: flat while latency rises = at the ceiling
```

## 2. Classify
| Pattern | Meaning |
| --- | --- |
| Throughput flat near ~290 tokens/s, running high, waiting > 0 | **Saturation**: more load than one replica can serve |
| Throughput dropped, latency up, running low | **Degradation**: something slowed the replica (CPU throttling, noisy neighbour, node issue) |
| Latency up only for some requests | **Request mix**: longer prompts / `max_tokens`; check request sizes |

For degradation, check CPU throttling of the pod:
```promql
rate(container_cpu_cfs_throttled_periods_total{namespace="llm"}[5m])
  / rate(container_cpu_cfs_periods_total{namespace="llm"}[5m])
```

## 3. Mitigate
- **Saturation** → add capacity: `kubectl -n llm patch isvc vllm-cpu --type=merge -p '{"spec":{"predictor":{"minReplicas":2}}}'`
  (needs a node with 4 free CPUs; check `kubectl describe nodes | grep -A6 "Allocated resources"`).
  If no capacity: shed load at the client / gateway (rate limit) rather than letting every request time out.
- **Degradation** → find the cause (throttling, node pressure) before scaling; more replicas on a sick node do not help.

## 4. Verify
- p95 back under 5 s, `waiting` back to 0, burn-rate alert resolves.

## 5. Follow up
- Postmortem with the numbers: peak concurrency, p95, how much budget was spent.
- Capacity reference (from the load test): one replica holds p95 < 5 s up to about 4 concurrent requests.
