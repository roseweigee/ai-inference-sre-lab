#!/usr/bin/env bash
# Build a PDF from a docs/labs markdown file: pandoc -> HTML (images inlined) -> headless Chrome print.
# Usage: docs/pdf/build.sh docs/labs/AWS-FIRST-RUN.zh-TW.md "Rhosyn Wei（魏弘芃）"
set -euo pipefail
src=${1:?markdown file}; author=${2:-}
here=$(cd "$(dirname "$0")" && pwd)
out="$here/$(basename "${src%.md}").pdf"
html=$(mktemp --suffix=.html)
pandoc "$src" -f gfm -t html5 --standalone --embed-resources \
  --resource-path="$(dirname "$src")" --css "$here/style.css" \
  --metadata pagetitle="$(head -1 "$src" | sed 's/^# //')" -o "$html"
if [[ -n "$author" ]]; then
  sed -i "0,/<\/h1>/s|</h1>|</h1><p class=\"byline\">$author · github.com/roseweigee/ai-inference-sre-lab</p>|" "$html"
fi
google-chrome --headless=new --no-sandbox --disable-gpu --no-pdf-header-footer \
  --print-to-pdf="$out" "file://$html" 2>/dev/null
rm -f "$html"
echo "$out"
