#!/usr/bin/env bash
# Write ansible/inventory/hosts.ini from the Terraform outputs of an environment (default dev).
# Run after every `terraform apply`: Spot instances get new public IPs when they come back from a stop.
set -euo pipefail
cd "$(dirname "$0")/../.."
ENV=${1:-dev}
terraform -chdir="infra/aws/envs/$ENV" output -raw ansible_inventory > ansible/inventory/hosts.ini
echo "wrote ansible/inventory/hosts.ini from infra/aws/envs/$ENV:"
grep -E '^[a-z0-9-]+ ansible_host' ansible/inventory/hosts.ini
