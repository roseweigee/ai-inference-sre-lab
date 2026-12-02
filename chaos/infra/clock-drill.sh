#!/usr/bin/env bash
# Drill: clock skew on one node. Two levels:
#   ./chaos/infra/clock-drill.sh skew 10min   → JWTs issued elsewhere look expired on this node
#   ./chaos/infra/clock-drill.sh skew 400days → k3s certificates (valid 1 year) look expired → node NotReady
#   ./chaos/infra/clock-drill.sh jwt          → issue a 5-min JWT with YOUR clock, verify it on the node
#   ./chaos/infra/clock-drill.sh status       → clock and time-sync state on every node
#   ./chaos/infra/clock-drill.sh restore      → re-enable time sync, step the clock, restart the agent
# NODE defaults to k3s-agent-1 (its Kubernetes node name equals the inventory name, see site.yml).
# Follow chaos/runbooks/RUNBOOK-CLOCK-SKEW.md. Times go to chaos/postmortems/clock-timeline.txt.
set -euo pipefail
cd "$(dirname "$0")/../.."
NODE=${NODE:-k3s-agent-1}
ANS="ansible -i ansible/inventory/hosts.ini"
export ANSIBLE_CONFIG=ansible/ansible.cfg
LOG=chaos/postmortems/clock-timeline.txt
SECRET=${SECRET:-drill-shared-secret}
stamp() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

case "${1:-}" in
  status)
    $ANS k3s -b -m shell -a 'date -u; timedatectl show -p NTPSynchronized -p NTP; chronyc tracking 2>/dev/null | grep -E "System time|Leap" || true'
    ;;
  skew)
    OFFSET=${2:?usage: skew 10min|400days}
    stamp "DRILL START: $NODE clock +$OFFSET (time sync stopped)"
    # Stop whichever sync daemon the image uses (GCP/AWS Ubuntu: chrony; others: systemd-timesyncd),
    # otherwise it pulls the clock back within seconds.
    $ANS "$NODE" -b -m shell -a "systemctl stop chrony 2>/dev/null || true; timedatectl set-ntp false; date -s '+$OFFSET'; date -u"
    ;;
  jwt)
    now=$(date +%s)
    head=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
    body=$(printf '{"sub":"drill","iat":%d,"nbf":%d,"exp":%d}' "$now" "$now" $((now + 300)) | b64url)
    sig=$(printf '%s.%s' "$head" "$body" | openssl dgst -sha256 -hmac "$SECRET" -binary | b64url)
    kubectl create namespace drill --dry-run=client -o yaml | kubectl apply -f -
    kubectl -n drill create configmap jwt-verify --from-file=chaos/infra/jwt-verify.py \
      --dry-run=client -o yaml | kubectl apply -f -
    for leeway in 0 60; do
      kubectl -n drill delete pod "jwt-check-$leeway" --ignore-not-found --wait=true >/dev/null
      kubectl -n drill run "jwt-check-$leeway" --image=python:3.12-alpine --restart=Never \
        --overrides="{\"spec\":{\"nodeName\":\"$NODE\",\"containers\":[{\"name\":\"c\",\"image\":\"python:3.12-alpine\",\"command\":[\"python\",\"/app/jwt-verify.py\"],\"env\":[{\"name\":\"TOKEN\",\"value\":\"$head.$body.$sig\"},{\"name\":\"SECRET\",\"value\":\"$SECRET\"},{\"name\":\"LEEWAY\",\"value\":\"$leeway\"}],\"volumeMounts\":[{\"name\":\"app\",\"mountPath\":\"/app\"}]}],\"volumes\":[{\"name\":\"app\",\"configMap\":{\"name\":\"jwt-verify\"}}]}}"
      kubectl -n drill wait "pod/jwt-check-$leeway" --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s >/dev/null || true
      echo "--- leeway ${leeway}s on $NODE ---"; kubectl -n drill logs "jwt-check-$leeway"
    done
    echo "your clock (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')"
    ;;
  restore)
    stamp "MITIGATION: re-enable time sync on $NODE"
    $ANS "$NODE" -b -m shell -a 'timedatectl set-ntp true; if systemctl list-unit-files chrony.service >/dev/null 2>&1; then systemctl start chrony; sleep 2; chronyc makestep; fi; date -u'
    # kubelet may have given up on its connection to the API server while certs looked expired
    $ANS "$NODE" -b -m shell -a 'systemctl restart k3s-agent'
    stamp "time sync on, k3s-agent restarted; wait for the node to be Ready"
    ;;
  *) echo "usage: $0 status|skew <offset>|jwt|restore"; exit 1 ;;
esac
