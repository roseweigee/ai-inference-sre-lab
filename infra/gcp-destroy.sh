#!/usr/bin/env bash
set -euo pipefail
PROJECT="${PROJECT:-$(gcloud config get-value project)}"
ZONE="${ZONE:-asia-east1-b}"
NODES="${NODES:-k3s-server k3s-agent-1}"

gcloud compute instances delete $NODES --project="$PROJECT" --zone="$ZONE" --quiet

# Phase 2 GPU node (may live in a different zone)
GPU_ZONE="${GPU_ZONE:-asia-east1-a}"
if gcloud compute instances describe k3s-agent-gpu --project="$PROJECT" --zone="$GPU_ZONE" >/dev/null 2>&1; then
  gcloud compute instances delete k3s-agent-gpu --project="$PROJECT" --zone="$GPU_ZONE" --quiet
fi
gcloud compute firewall-rules delete k3s-lab-internal k3s-lab-admin --project="$PROJECT" --quiet || true
