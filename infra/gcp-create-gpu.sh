#!/usr/bin/env bash
# Phase 2: add one Spot GPU VM (G2 = NVIDIA L4, 24 GB) as a worker node.
# Prereq: GPU quota. New projects usually start at 0 — request it first:
#   gcloud compute regions describe $REGION --format="table(quotas.metric,quotas.limit,quotas.usage)" | grep -iE 'L4|GPUS_ALL'
#   Console → IAM & Admin → Quotas: GPUS_ALL_REGIONS ≥ 1 and PREEMPTIBLE_NVIDIA_L4_GPUS ≥ 1 in your region
set -euo pipefail

PROJECT="${PROJECT:-$(gcloud config get-value project)}"
ZONE="${ZONE:-asia-east1-a}"          # check L4 availability: gcloud compute accelerator-types list --filter="name=nvidia-l4"
NAME="${NAME:-k3s-agent-gpu}"
MACHINE="${MACHINE:-g2-standard-8}"   # g2-standard-* includes 1x L4
SSH_USER="${SSH_USER:-ubuntu}"

gcloud compute instances create "$NAME" \
  --project="$PROJECT" --zone="$ZONE" \
  --machine-type="$MACHINE" \
  --provisioning-model=SPOT --instance-termination-action=DELETE \
  --maintenance-policy=TERMINATE \
  --image-family=ubuntu-2204-lts --image-project=ubuntu-os-cloud \
  --boot-disk-size=100GB \
  --tags=k3s-lab \
  --metadata=ssh-keys="${SSH_USER}:$(cat ~/.ssh/id_ed25519.pub)"

gcloud compute instances describe "$NAME" --project="$PROJECT" --zone="$ZONE" \
  --format="table(name,networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].networkIP)"
echo "Add it under [gpu_agents] in ansible/inventory/hosts.ini, then: make cluster && make gpu-node"
echo "Note: the server VM must be in the same VPC; a different zone in the same region is fine."
