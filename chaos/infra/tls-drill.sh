#!/usr/bin/env bash
# Drill: break TLS on purpose, then diagnose with openssl.
#   ./chaos/infra/tls-drill.sh setup     → CA + valid cert, deploy server and client (client logs OK)
#   ./chaos/infra/tls-drill.sh expired   → replace the cert with one that expired yesterday
#   ./chaos/infra/tls-drill.sh wrong-san → replace the cert with one for the wrong hostname
#   ./chaos/infra/tls-drill.sh restore   → valid cert again
#   ./chaos/infra/tls-drill.sh cleanup   → delete namespace drill
# Follow chaos/runbooks/RUNBOOK-TLS.md. Times go to chaos/postmortems/tls-timeline.txt.
set -euo pipefail
cd "$(dirname "$0")/../.."
WORK=chaos/infra/.tls            # keys live here; .gitignore'd
LOG=chaos/postmortems/tls-timeline.txt
HOST=tls-demo.drill.svc.cluster.local
mkdir -p "$WORK"

stamp() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }

ca() {
  [ -f "$WORK/ca.crt" ] && return
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/ca.key" -out "$WORK/ca.crt" \
    -subj "/CN=drill-lab-ca" -days 30 2>/dev/null
}

# leaf <days> <dns-name>: negative days → notAfter is in the past (already expired)
leaf() {
  openssl req -newkey rsa:2048 -nodes -keyout "$WORK/tls.key" -out "$WORK/tls.csr" -subj "/CN=$2" 2>/dev/null
  printf "subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n" "$2" > "$WORK/ext.cnf"
  openssl x509 -req -in "$WORK/tls.csr" -CA "$WORK/ca.crt" -CAkey "$WORK/ca.key" -CAcreateserial \
    -out "$WORK/tls.crt" -days "$1" -extfile "$WORK/ext.cnf" 2>/dev/null
  openssl x509 -in "$WORK/tls.crt" -noout -subject -dates -ext subjectAltName
}

push_cert() {
  kubectl -n drill create secret tls tls-demo-cert --cert="$WORK/tls.crt" --key="$WORK/tls.key" \
    --dry-run=client -o yaml | kubectl apply -f -
  # nginx reads the cert at start: restart so the new one is served
  kubectl -n drill rollout restart deploy/tls-demo
  kubectl -n drill rollout status deploy/tls-demo --timeout=120s
}

case "${1:-}" in
  setup)
    ca; leaf 30 "$HOST"
    kubectl apply -f chaos/infra/tls-demo.yaml
    kubectl -n drill create secret generic tls-demo-ca --from-file=ca.crt="$WORK/ca.crt" \
      --dry-run=client -o yaml | kubectl apply -f -
    push_cert
    kubectl -n drill rollout status deploy/tls-client --timeout=120s
    echo "Watch: kubectl -n drill logs -f deploy/tls-client"
    ;;
  expired)
    stamp "DRILL START: serving a certificate that expired yesterday"
    leaf -1 "$HOST"; push_cert
    stamp "expired cert deployed"
    ;;
  wrong-san)
    stamp "DRILL START: serving a certificate for the wrong hostname"
    leaf 30 "wrong.example.internal"; push_cert
    stamp "wrong-SAN cert deployed"
    ;;
  restore)
    stamp "MITIGATION: issuing a valid certificate"
    leaf 30 "$HOST"; push_cert
    stamp "valid cert deployed; confirm client logs OK"
    ;;
  cleanup)
    kubectl delete namespace drill --ignore-not-found
    rm -rf "$WORK"
    ;;
  *) echo "usage: $0 setup|expired|wrong-san|restore|cleanup"; exit 1 ;;
esac
