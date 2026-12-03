#!/usr/bin/env bash
# Does OpenMP spin-waiting eat the CFS quota?  KMP_BLOCKTIME experiment on the CPU Manager static setup.
#
# Background (docs/labs/AMD-EPYC-CPU-TUNING.zh-TW.md §5): under load, ~11% of the node's CPU time was
# libiomp5's kmp_flag_64::wait. After finishing its share of a parallel region an Intel OpenMP thread keeps
# spinning for KMP_BLOCKTIME milliseconds before it sleeps. Spinning is CPU time, so inside a cgroup it is
# charged to the quota.
#
# Why a patched file and not just an env var: vLLM sets the worker's OpenMP environment itself, in
# vllm/utils/ompmultiprocessing.py (OMPProcessManager.configure_omp_envs):
#     envs_dict["KMP_BLOCKTIME"] = "5"     # "A value of 5 masks thread underutilization.
#                                          #  Set to 1 when debugging thread utilization issues."
# and writes it into os.environ before starting the worker, so KMP_BLOCKTIME on the container does not
# reach the worker (first attempt, 17:13: the worker did not see our value). This script copies that file out
# of the running pod, changes the one line to read VLLM_KMP_BLOCKTIME (default "5", so nothing changes unless
# the variable is set), and mounts it back over the original with a ConfigMap. The image is untouched and
# removing the mount restores it.
#
#   A   as deployed, vLLM's own 5 ms                  (measured 17:06: 213.17 tok/s, throttled 36.5%)
#   B   patched file, VLLM_KMP_BLOCKTIME=0: a thread with nothing to do sleeps at once
#   C   patched file, VLLM_KMP_BLOCKTIME=1: the value vLLM's comment suggests for debugging
#   A2  patched file, variable unset (= 5): checks that the patch itself changes nothing, and catches drift
#
# How the value is verified: /proc/<pid>/environ is NOT reliable here. It shows the environment block a
# process was exec'd with; a worker created by fork() inherits its parent's in-memory os.environ (where vLLM
# put the value) but /proc still shows the parent's original block (17:13 and 17:20: only OMP_NUM_THREADS).
# Instead every phase sets KMP_SETTINGS=1, which makes the Intel OpenMP runtime print the settings it actually
# uses ("KMP_BLOCKTIME='0'") to stderr when it initialises, i.e. into the pod log. The API server and the
# EngineCore print their own block too (default 200 ms), so the check looks for the expected value among them.
#
# Usage:  ./bench/experiments-blocktime.sh                      # B C A2 (A already measured), 400 requests each
#         PHASES="A B C A2" ./bench/experiments-blocktime.sh    # all four
#         REQS=800 ./bench/experiments-blocktime.sh             # longer runs
# Results: bench/results/blocktime.csv and blocktime-meta.csv
set -euo pipefail
cd "$(dirname "$0")/.."
source bench/lib.sh

CONC=${CONC:-8}
REQS=${REQS:-400}
PHASES=${PHASES:-B C A2}
OUT=bench/results/blocktime.csv
META=bench/results/blocktime-meta.csv
CM=vllm-omp-patch
PATCHED=/tmp/ompmultiprocessing.py

omp_blocktimes() {  # KMP_BLOCKTIME values the OpenMP runtimes in the pod report (needs KMP_SETTINGS=1)
  kubectl -n "$NS" logs "$(pod_name)" 2>/dev/null \
    | grep -oE "KMP_BLOCKTIME='?[0-9]+" | sed "s/.*=//; s/'//" | sort -un | tr '\n' ' '
}

src_path() {  # where vllm/utils/ompmultiprocessing.py lives in the image
  # shellcheck disable=SC2016
  kubectl -n "$NS" exec "$(pod_name)" -- sh -c 'ls /opt/venv/lib/python3*/site-packages/vllm/utils/ompmultiprocessing.py'
}

make_patch() {  # copy the file out of the pod, change the one line, store it as a ConfigMap
  local path; path=$(src_path)
  kubectl -n "$NS" exec "$(pod_name)" -- cat "$path" > "$PATCHED"
  python3 - "$PATCHED" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = 'envs_dict["KMP_BLOCKTIME"] = "5"'
new = 'envs_dict["KMP_BLOCKTIME"] = os.environ.get("VLLM_KMP_BLOCKTIME", "5")  # patched by bench/experiments-blocktime.sh'
if new not in s:
    if s.count(old) != 1:
        sys.exit(f"expected exactly one line {old!r} in {p}; vLLM changed, update this script")
    s = s.replace(old, new)
open(p, "w").write(s)
PY
  kubectl -n "$NS" create configmap "$CM" --from-file=ompmultiprocessing.py="$PATCHED" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "$path" > /tmp/blocktime-src-path
  log "patched copy of $path stored as ConfigMap $CM"
}

set_isvc() {  # mount: yes|no   value: VLLM_KMP_BLOCKTIME value or "" (unset)
  local mount=$1 value=$2
  kubectl -n "$NS" get isvc "$ISVC" -o json | python3 -c '
import json, sys
mount, value, cm, path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
o = json.load(sys.stdin)
o.pop("status", None)
o["metadata"].pop("managedFields", None)
pred = o["spec"]["predictor"]
c = pred["containers"][0]
# env: drop our own variables, then add back what this phase wants
c["env"] = [e for e in c.get("env", []) if e.get("name") not in ("KMP_BLOCKTIME", "VLLM_KMP_BLOCKTIME", "KMP_SETTINGS")]
if mount == "yes":
    c["env"].append({"name": "KMP_SETTINGS", "value": "1"})   # OpenMP prints its effective settings to the log
if value:
    c["env"].append({"name": "VLLM_KMP_BLOCKTIME", "value": value})
vols = [v for v in pred.get("volumes", []) if v.get("name") != cm]
mounts = [m for m in c.get("volumeMounts", []) if m.get("name") != cm]
if mount == "yes":
    vols.append({"name": cm, "configMap": {"name": cm}})
    # subPath mounts one file over the original; the rest of the vllm package stays as built
    mounts.append({"name": cm, "mountPath": path, "subPath": "ompmultiprocessing.py", "readOnly": True})
if vols:
    pred["volumes"] = vols
else:
    pred.pop("volumes", None)
if mounts:
    c["volumeMounts"] = mounts
else:
    c.pop("volumeMounts", None)
json.dump(o, sys.stdout)
' "$mount" "$value" "$CM" "$(cat /tmp/blocktime-src-path)" | kubectl replace -f - >/dev/null
}

phase() {  # label mount value expected_blocktime
  local label=$1 mount=$2 value=$3 want=$4 seen
  log "=== phase $label: patched file ${mount}, VLLM_KMP_BLOCKTIME=${value:-unset} (expect worker KMP_BLOCKTIME=$want)"
  set_isvc "$mount" "$value"
  wait_rollout
  run_load "check-$label" "$CONC" 8 - >/dev/null      # make sure the worker has run OpenMP code
  seen=$(omp_blocktimes)
  log "OpenMP runtimes in the pod report KMP_BLOCKTIME: ${seen:-nothing}"
  if ! grep -qw "$want" <<<"$seen"; then
    log "no runtime reports KMP_BLOCKTIME=$want. Stopping: this phase would measure the wrong thing."
    kubectl -n "$NS" logs "$(pod_name)" | grep -iE "KMP_|OMP:" | head -30
    exit 1
  fi
  measure "blocktime-$label" "$CONC" "$REQS" "$OUT" "$META" "static,guaranteed6,auto,blocktimes=${seen// /;}"
}

log "vLLM now: $(cpuset_info)   (qos|cpus_allowed|omp cores)"
if ! cpuset_info | grep -q '^Guaranteed|'; then
  log "expected the CPU Manager static + Guaranteed setup (§4). Run PHASES=static ./bench/grafana-sustained.sh first."
  exit 1
fi
make_patch

for p in $PHASES; do
  case $p in
    A)  phase A  no  ""  5 ;;
    B)  phase B  yes 0   0 ;;
    C)  phase C  yes 1   1 ;;
    A2) phase A2 yes ""  5 ;;
    *)  log "unknown phase $p"; exit 1 ;;
  esac
done

log "restoring: no patched file, no override"
set_isvc no ""
wait_rollout

echo
column -t -s'|' "$META"
log "done. Results: $OUT and $META."
