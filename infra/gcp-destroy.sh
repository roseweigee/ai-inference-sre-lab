#!/usr/bin/env bash
set -euo pipefail
PROJECT="${PROJECT:-$(gcloud config get-value project)}"
ZONE="${ZONE:-asia-east1-b}"
NODES="${NODES:-k3s-server k3s-agent-1}"

gcloud compute instances delete $NODES --project="$PROJECT" --zone="$ZONE" --quiet
gcloud compute firewall-rules delete k3s-lab-internal k3s-lab-admin --project="$PROJECT" --quiet || true
