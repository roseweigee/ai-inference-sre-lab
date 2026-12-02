#!/usr/bin/env bash
# Drill: lose one NGINX behind the NLB and measure what clients see.
#   ./chaos/infra/nginx-failover.sh probe          → 1 request/s through the NLB, logs status + latency (Ctrl-C to stop)
#   ./chaos/infra/nginx-failover.sh stop nginx-1   → stop nginx on one instance
#   ./chaos/infra/nginx-failover.sh start nginx-1  → start it again
# Run `probe` in one terminal, `stop` in another. Count the failed seconds = client-visible impact.
# The NLB removes a target after 2 failed /healthz checks 10 s apart (~20 s); connections already routed
# to the stopped NGINX fail until then. Results → chaos/postmortems/nginx-failover-timeline.txt.
set -euo pipefail
cd "$(dirname "$0")/../.."
LOG=chaos/postmortems/nginx-failover-timeline.txt
export ANSIBLE_CONFIG=ansible/ansible.cfg
stamp() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }

case "${1:-}" in
  probe)
    NLB=$(terraform -chdir=infra/aws/envs/dev output -raw endpoint | sed -E 's#https://([^/]+)/.*#\1#')
    : "${VLLM_API_KEY:?export VLLM_API_KEY first}"
    while true; do
      code=$(curl -sk -o /dev/null -w '%{http_code} %{time_total}' --max-time 5 \
        "https://$NLB/v1/models" -H "Authorization: Bearer $VLLM_API_KEY" || echo "000 timeout")
      echo "$(date '+%H:%M:%S') $code" | tee -a "$LOG"
      sleep 1
    done
    ;;
  stop|start)
    HOST=${2:?usage: $0 stop|start nginx-1}
    stamp "DRILL: systemctl $1 nginx on $HOST"
    ansible -i ansible/inventory/hosts.ini "$HOST" -b -m service -a "name=nginx state=$([ "$1" = stop ] && echo stopped || echo started)"
    ;;
  *) echo "usage: $0 probe | stop <host> | start <host>"; exit 1 ;;
esac
