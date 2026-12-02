#!/usr/bin/env bash
# Drill: break cluster DNS two different ways, diagnose with dig from a debug pod.
#   ./chaos/infra/dns-drill.sh debug-pod   → start a netshoot pod in llm (dig, nslookup, tcpdump)
#   ./chaos/infra/dns-drill.sh check       → resolve an in-cluster and an external name
#   ./chaos/infra/dns-drill.sh coredns     → scenario 1: CoreDNS scaled to 0 (whole cluster)
#   ./chaos/infra/dns-drill.sh netpol      → scenario 2: egress policy in llm forgets port 53
#   ./chaos/infra/dns-drill.sh restore     → undo both
# Follow chaos/runbooks/RUNBOOK-DNS.md. Times go to chaos/postmortems/dns-timeline.txt.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=llm
LOG=chaos/postmortems/dns-timeline.txt
stamp() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }

case "${1:-}" in
  debug-pod)
    kubectl -n "$NS" run dnsdebug --image=nicolaka/netshoot:v0.13 --restart=Never \
      --overrides='{"spec":{"containers":[{"name":"dnsdebug","image":"nicolaka/netshoot:v0.13","command":["sleep","86400"],"resources":{"requests":{"cpu":"10m","memory":"32Mi"},"limits":{"memory":"128Mi"}}}]}}' \
      2>/dev/null || true
    kubectl -n "$NS" wait pod/dnsdebug --for=condition=Ready --timeout=120s
    ;;
  check)
    for name in vault.vault.svc.cluster.local huggingface.co; do
      printf "%-35s " "$name"
      kubectl -n "$NS" exec dnsdebug -- dig +short +time=2 +tries=1 "$name" | head -1 || echo "FAILED"
    done
    ;;
  coredns)
    stamp "DRILL START: CoreDNS scaled to 0"
    kubectl -n kube-system scale deploy/coredns --replicas=0
    ;;
  netpol)
    stamp "DRILL START: egress NetworkPolicy without DNS applied to $NS"
    kubectl apply -f chaos/infra/dns-egress-deny.yaml
    ;;
  restore)
    stamp "MITIGATION: restore CoreDNS and remove the egress policy"
    kubectl -n kube-system scale deploy/coredns --replicas=1
    kubectl -n "$NS" delete networkpolicy drill-egress-https-only --ignore-not-found
    kubectl -n kube-system rollout status deploy/coredns --timeout=120s
    ;;
  *) echo "usage: $0 debug-pod|check|coredns|netpol|restore"; exit 1 ;;
esac
