# Runbook: DNS resolution failures in the cluster

**Symptom:** `could not resolve host`, `i/o timeout` to `10.43.0.10:53`, `no such host`; pods that start
fine but fail on their first outbound call (model download, Vault, database).
Drill: `chaos/infra/dns-drill.sh coredns|netpol` (start `debug-pod` first).

## 1. Scope it (≤ 2 min): one namespace or the whole cluster?
```bash
kubectl -n llm exec dnsdebug -- dig +short kubernetes.default.svc.cluster.local
kubectl -n default run t --rm -it --image=nicolaka/netshoot:v0.13 --restart=Never -- dig +short kubernetes.default.svc.cluster.local
```
Fails everywhere → CoreDNS itself. Fails only in `llm` → something specific to that namespace (NetworkPolicy).

## 2. Is CoreDNS there and reachable?
```bash
kubectl -n kube-system get deploy coredns                 # READY 0/0 → scaled down / crashlooping
kubectl -n kube-system get endpoints kube-dns             # no addresses → nothing behind the Service
kubectl -n kube-system logs deploy/coredns --tail=20
kubectl -n llm exec dnsdebug -- cat /etc/resolv.conf      # nameserver 10.43.0.10, search list, ndots:5
```

## 3. Is the path to port 53 open?
```bash
kubectl -n llm get networkpolicy
kubectl -n llm exec dnsdebug -- dig +time=2 +tries=1 @10.43.0.10 kubernetes.default.svc.cluster.local
# timeout (not NXDOMAIN) while CoreDNS is healthy → packets are dropped on the way
kubectl -n llm exec dnsdebug -- tcpdump -ni any port 53 -c 10    # queries leave, no answers come back
```
`NXDOMAIN` = the server answered "no such name" (typo, wrong namespace). **Timeout** = no answer at all
(CoreDNS down, policy, network). The distinction tells you where to look.

## 4. Mitigate
`chaos/infra/dns-drill.sh restore`. For the policy case the real fix is to add the DNS rule:
```yaml
- to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } } }]
  ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }]
```

## 5. Prevent
- Every default-deny egress template ships with the DNS rule; test policies in CI (e.g. Kyverno).
- Alert on CoreDNS: `kube_deployment_status_replicas_available{deployment="coredns"} < 1`,
  and `coredns_dns_responses_total{rcode="SERVFAIL"}` rate.
- `ndots:5` makes every external lookup try the search domains first; use FQDNs with a trailing dot
  (`huggingface.co.`) in hot paths.
