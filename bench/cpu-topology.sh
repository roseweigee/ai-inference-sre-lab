#!/usr/bin/env bash
# Print the CPU topology of the inference node(s): model, sockets, NUMA, SMT, and which CPUs share
# an L3 cache (on AMD EPYC: one L3 per CCX/CCD). Saved to bench/results/topology-<host>.txt.
#   ./bench/cpu-topology.sh            (all hosts in [agents])
set -euo pipefail
cd "$(dirname "$0")/.."
export ANSIBLE_CONFIG=ansible/ansible.cfg
INV=${INVENTORY:-ansible/inventory/hosts.ini}
mkdir -p bench/results
# shellcheck disable=SC2016  # expanded on the remote host, not here
ansible -i "$INV" agents -b -m shell -a '
  echo "== $(hostname) / $(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null)"
  lscpu | grep -E "Model name|^CPU\(s\)|Thread\(s\) per core|Core\(s\) per socket|Socket\(s\)|NUMA node\(s\)|L3"
  echo "-- CPUs sharing an L3 cache (one line per CCX):"
  cat /sys/devices/system/cpu/cpu*/cache/index3/shared_cpu_list | sort -u
  echo "-- lscpu -e:"
  lscpu -e=CPU,CORE,SOCKET,NODE,CACHE' | tee "bench/results/topology-$(date +%Y%m%d-%H%M).txt"
