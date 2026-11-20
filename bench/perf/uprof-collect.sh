#!/usr/bin/env bash
# AMD uProf time-based profiling during load.  usage: uprof-collect.sh <seconds> <out_dir>
# Install uProf first (see UPROF.md). Exits quietly if it is not installed.
set -uo pipefail
DUR="${1:-60}"
OUT="${2:-/tmp/perf-out}"
UPROF="${UPROF:-/opt/AMDuProf/bin/AMDuProfCLI}"

if [ ! -x "$UPROF" ]; then
  echo "AMD uProf not installed at $UPROF — skipping"
  exit 0
fi

mkdir -p "$OUT/uprof"
# tbp = time-based profiling (works without full PMU access); -a = system-wide; -d = duration
"$UPROF" collect --config tbp -a -d "$DUR" -o "$OUT/uprof"
"$UPROF" report -i "$OUT/uprof" -o "$OUT/uprof-report" || true
echo "uProf output in $OUT/uprof-report"
