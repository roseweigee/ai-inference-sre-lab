#!/usr/bin/env bash
# End-to-end check of the platform standards on a real cluster (kind locally, kind in CI, or the lab's k3s).
#
#   1. install Kyverno (Helm) and the policies in Audit mode
#   2. create a team namespace  → it must get default-quota and default-limits (GeneratingPolicy)
#   3. switch every ValidatingPolicy to Deny
#   4. server-side dry-run of tests/deployments.yaml: the compliant one and the platform-namespace one are
#      accepted, every broken one is rejected by the admission webhook (nothing is actually created)
#
# Usage: policy/kyverno/e2e.sh            (current kubectl context)
#        KYVERNO_CHART_VERSION=3.9.2 policy/kyverno/e2e.sh
set -euo pipefail
cd "$(dirname "$0")"
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

log "installing Kyverno ${KYVERNO_CHART_VERSION:-(latest chart)}"
helm repo add kyverno https://kyverno.github.io/kyverno/ >/dev/null 2>&1 || true
helm repo update kyverno >/dev/null
helm upgrade --install kyverno kyverno/kyverno -n kyverno --create-namespace \
  ${KYVERNO_CHART_VERSION:+--version "$KYVERNO_CHART_VERSION"} --wait --timeout 10m >/dev/null
kubectl -n kyverno get deploy -o custom-columns=NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image

log "applying policies (Audit)"
kubectl apply -f policies/ >/dev/null
sleep 15   # Kyverno configures its admission webhooks asynchronously after the policies are accepted
kubectl get validatingpolicies.policies.kyverno.io,generatingpolicies.policies.kyverno.io

log "creating namespace team-a: expect a generated ResourceQuota and LimitRange"
kubectl create namespace team-a --dry-run=client -o yaml | kubectl apply -f - >/dev/null
for _ in $(seq 1 20); do
  kubectl -n team-a get resourcequota default-quota >/dev/null 2>&1 && \
  kubectl -n team-a get limitrange default-limits >/dev/null 2>&1 && break
  sleep 3
done
kubectl -n team-a get resourcequota,limitrange
kubectl -n team-a get resourcequota default-quota >/dev/null   # fails the script if it never appeared

log "switching every ValidatingPolicy to Deny"
for p in $(kubectl get validatingpolicies.policies.kyverno.io -o name); do
  kubectl patch "$p" --type=merge -p '{"spec":{"validationActions":["Deny"]}}' >/dev/null
done
sleep 10   # let the webhook configuration pick up the change

log "server-side dry run of every deployment in tests/deployments.yaml (nothing is created)"
# One object per request: with several objects in one file kubectl's error does not say which one was denied.
tmp=$(mktemp -d)
awk -v d="$tmp" 'BEGIN{n=0; f=d"/0.yaml"} /^---/{n++; f=d"/"n".yaml"; next} {print > f}' tests/deployments.yaml

check_denied() {  # file → prints "accepted" or "denied: <reason>"
  local out
  if out=$(kubectl apply --dry-run=server -f "$1" 2>&1); then echo accepted; else echo "denied: ${out##*denied the request: }"; fi
}
for _ in $(seq 1 12); do   # retry until the Deny change has reached the webhook
  [[ "$(check_denied "$tmp/1.yaml")" == denied* ]] && break
  sleep 5
done

fail=0
for f in "$tmp"/*.yaml; do
  name=$(awk '/^  name:/{print $2; exit}' "$f")
  # "denied" must come from a Kyverno policy, not from the API server's own validation
  case $name in good|platform-ns) want=accepted ;; *) want="denied: Policy" ;; esac
  got=$(check_denied "$f")
  printf '  %-18s want %-14s got %s\n' "$name" "$want" "${got:0:110}"
  [[ "$got" == "$want"* ]] || fail=1
done
rm -rf "$tmp"
if [ "$fail" != 0 ]; then log "some checks failed"; exit 1; fi
log "all checks passed: 2 accepted, 8 denied, namespace defaults generated"
