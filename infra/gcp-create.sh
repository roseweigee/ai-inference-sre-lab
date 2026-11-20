#!/usr/bin/env bash
# Create Spot AMD EPYC VMs for the lab. C3D = 4th Gen EPYC (Genoa), N2D = Milan/Rome.
set -euo pipefail

PROJECT="${PROJECT:-$(gcloud config get-value project)}"
ZONE="${ZONE:-asia-east1-b}"          # check C3D availability: gcloud compute machine-types list --filter="name~c3d" --zones=$ZONE
MACHINE="${MACHINE:-c3d-standard-8}"
NODES="${NODES:-k3s-server k3s-agent-1}"
SSH_USER="${SSH_USER:-ubuntu}"

for name in $NODES; do
  gcloud compute instances create "$name" \
    --project="$PROJECT" --zone="$ZONE" \
    --machine-type="$MACHINE" \
    --provisioning-model=SPOT --instance-termination-action=DELETE \
    --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
    --boot-disk-size=60GB \
    --tags=k3s-lab \
    --metadata=ssh-keys="${SSH_USER}:$(cat ~/.ssh/id_ed25519.pub)"
done

# Allow intra-cluster traffic and your IP for the API server
MYIP="$(curl -s https://ifconfig.me)/32"
gcloud compute firewall-rules create k3s-lab-internal --project="$PROJECT" \
  --allow=all --source-tags=k3s-lab --target-tags=k3s-lab 2>/dev/null || true
gcloud compute firewall-rules create k3s-lab-admin --project="$PROJECT" \
  --allow=tcp:22,tcp:6443 --source-ranges="$MYIP" --target-tags=k3s-lab 2>/dev/null || true

gcloud compute instances list --project="$PROJECT" --filter="tags.items=k3s-lab" \
  --format="table(name,networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].networkIP)"
echo "Copy the IPs into ansible/inventory/hosts.ini"
