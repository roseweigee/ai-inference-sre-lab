#!/usr/bin/env bash
# Fetch current On-Demand and Spot prices for the lab's instance types into finops/prices.json.
# Needs AWS credentials (any read-only role works). Prices change: re-run before each report.
set -euo pipefail
cd "$(dirname "$0")/.."
REGION=${REGION:-ap-northeast-1}
TYPES=${TYPES:-"m7a.xlarge m7a.2xlarge c7a.2xlarge t4g.small g6.xlarge"}

ondemand() {  # the Pricing API lives in us-east-1 whatever region you price
  aws pricing get-products --region us-east-1 --service-code AmazonEC2 --output json \
    --filters "Type=TERM_MATCH,Field=instanceType,Value=$1" "Type=TERM_MATCH,Field=regionCode,Value=$REGION" \
              "Type=TERM_MATCH,Field=operatingSystem,Value=Linux" "Type=TERM_MATCH,Field=tenancy,Value=Shared" \
              "Type=TERM_MATCH,Field=preInstalledSw,Value=NA" "Type=TERM_MATCH,Field=capacitystatus,Value=Used" \
  | jq -r '.PriceList[0] | fromjson | .terms.OnDemand[].priceDimensions[].pricePerUnit.USD' | head -1
}

spot() {      # cheapest AZ right now
  aws ec2 describe-spot-price-history --region "$REGION" --instance-types "$1" \
    --product-descriptions "Linux/UNIX" --start-time "$(date -u +%Y-%m-%dT%H:%M:%S)" \
    --query 'min(SpotPriceHistory[].SpotPrice)' --output text
}

{
  echo "{\"region\": \"$REGION\", \"fetched_at\": \"$(date -u +%Y-%m-%dT%H:%MZ)\", \"hourly_usd\": {"
  first=1
  for t in $TYPES; do
    [ $first = 1 ] || echo ","
    first=0
    printf '  "%s": {"on_demand": %s, "spot": %s}' "$t" "$(ondemand "$t")" "$(spot "$t")"
  done
  echo; echo "}}"
} > finops/prices.json
jq . finops/prices.json
