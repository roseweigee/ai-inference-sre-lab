#!/usr/bin/env bash
# Drill: simulate losing the worker node (as a Spot preemption would) and time the recovery.
#   ./chaos/node-down.sh stop    → stop the agent VM, record the time
#   ./chaos/node-down.sh start   → start it again, record the time
# Times go to chaos/postmortems/node-down-timeline.txt for the postmortem.
set -euo pipefail
NAME=${NAME:-k3s-agent-1}
ZONE=${ZONE:-asia-east1-b}
LOG=chaos/postmortems/node-down-timeline.txt

stamp() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }

case "${1:-}" in
  stop)
    stamp "DRILL START: stopping $NAME"
    gcloud compute instances stop "$NAME" --zone "$ZONE" --quiet
    stamp "VM stopped"
    echo "Now watch:  kubectl get nodes -w   and   kubectl -n llm get pods -o wide -w"
    echo "Follow chaos/runbooks/RUNBOOK-NODE-DOWN.md"
    ;;
  start)
    stamp "MITIGATION: starting $NAME"
    gcloud compute instances start "$NAME" --zone "$ZONE" --quiet
    stamp "VM started (note: the external IP may have changed; check gcloud compute instances list)"
    ;;
  *) echo "usage: $0 stop|start"; exit 1 ;;
esac
