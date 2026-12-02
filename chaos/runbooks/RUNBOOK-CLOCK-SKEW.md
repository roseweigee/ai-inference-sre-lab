# Runbook: clock skew

**Symptoms:** JWTs rejected as expired / not yet valid on some pods only; `x509: certificate has expired or
is not yet valid` in kubelet / k3s-agent logs; a node goes NotReady while the VM is healthy.
Drill: `chaos/infra/clock-drill.sh skew 10min` then `jwt`; `skew 400days` for the certificate case.

## 1. Confirm: compare clocks, don't trust one
```bash
./chaos/infra/clock-drill.sh status          # date, NTPSynchronized, chrony offset on every node
date -u                                       # your laptop
```
A node minutes (or days) away from the others is the finding. Pods use their node's clock.

## 2. Why things break
| Skew | What fails | Why |
|---|---|---|
| > token leeway (Spring default 60 s) | JWT validation on pods of that node | `exp` / `nbf` are compared with the local clock |
| node ahead past cert `notAfter` | kubelet ↔ API server TLS → node NotReady | k3s certificates are valid for 1 year |
| node behind cert `notBefore` | same, "not yet valid" | a freshly issued cert starts "in the future" |
| any | log ordering, metrics gaps, distributed tracing, TOTP, Kerberos (5 min) | everything that compares timestamps across machines |

```bash
sudo journalctl -u k3s-agent --since "-10 min" | grep -i x509     # on the node
```

## 3. Mitigate
`chaos/infra/clock-drill.sh restore`: re-enable sync, `chronyc makestep` (jump now instead of slewing for
hours), restart k3s-agent. On AWS the time source is `169.254.169.123` (Amazon Time Sync); on GCP it is the
metadata server. A large jump can make running processes misbehave: restart what depends on timers.

## 4. Prevent
- Alert: node_exporter `abs(node_timex_offset_seconds) > 0.05` and `node_timex_sync_status == 0`.
- Never stop chrony in images; give token validators a small leeway (30–60 s), not a large one.
