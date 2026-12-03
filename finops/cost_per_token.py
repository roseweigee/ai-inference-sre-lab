#!/usr/bin/env python3
"""Cost per 1M generated tokens for each benchmark setting, On-Demand vs Spot.

Inputs
  - bench CSVs from bench/loadtest.py (columns: label, concurrency, tokens_per_s, p95_s, ...)
  - finops/prices.json from finops/fetch-prices.sh (real prices, not hard-coded)

Model
  cluster $/h  = inference agents + fixed overhead (server, NGINX pair, NLB hourly charge)
  tokens/h     = tokens_per_s × 3600 × utilization × agents
  $/1M tokens  = cluster $/h ÷ tokens/h × 1,000,000

`utilization` matters most: a node that is busy 20% of the time costs 5× more per token than a node that
is always busy. The p95 column keeps the latency SLO in view: the cheapest row is useless if p95 breaks it.

Usage
  python3 finops/cost_per_token.py bench/results/experiments.csv --agent-type m7a.2xlarge --utilization 0.3
"""
import argparse
import csv
import json
from pathlib import Path


def load_rows(paths):
    rows = []
    for p in paths:
        with open(p) as f:
            rows += [r for r in csv.DictReader(f) if r.get("tokens_per_s")]
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("csv", nargs="+")
    ap.add_argument("--prices", default="finops/prices.json")
    ap.add_argument("--agent-type", default="m7a.2xlarge")
    ap.add_argument("--agents", type=int, default=1)
    ap.add_argument("--server-type", default="m7a.xlarge")
    ap.add_argument("--nginx-type", default="t4g.small")
    ap.add_argument("--nginx-count", type=int, default=2)
    ap.add_argument("--lb-hourly", type=float, default=0.0,
                    help="NLB fixed $/h for your region (AWS pricing page, Elastic Load Balancing); LCU charges are extra")
    ap.add_argument("--spot-scope", choices=["agents", "all"], default="agents",
                    help="agents: only inference nodes on Spot, server and NGINX On-Demand (the dev setup); all: everything on Spot")
    ap.add_argument("--utilization", type=float, default=1.0, help="share of the hour the agents are busy (0-1]")
    ap.add_argument("--slo-p95", type=float, default=None, help="mark rows whose p95 latency (s) breaks the SLO")
    ap.add_argument("--out", default=None, help="also write the table as CSV")
    a = ap.parse_args()

    if a.lb_hourly == 0:
        print("note: --lb-hourly not set, NLB cost excluded")
    prices = json.loads(Path(a.prices).read_text())
    hourly = prices["hourly_usd"]

    def price(t, market):
        try:
            v = hourly[t][market]
        except KeyError:
            raise SystemExit(f"{t} not in {a.prices}; run finops/fetch-prices.sh with TYPES including it")
        if v in (None, "", "None"):
            raise SystemExit(f"no {market} price for {t} in {a.prices}")
        return float(v)

    out = []
    for r in load_rows(a.csv):
        tps = float(r["tokens_per_s"])
        tokens_per_hour = tps * 3600 * a.utilization * a.agents
        row = {"label": r["label"], "concurrency": r["concurrency"], "tokens_per_s": tps, "p95_s": r.get("p95_s")}
        for market in ("on_demand", "spot"):
            fixed_market = market if a.spot_scope == "all" else "on_demand"
            cluster = (
                price(a.agent_type, market) * a.agents
                + price(a.server_type, fixed_market)
                + price(a.nginx_type, fixed_market) * a.nginx_count
                + a.lb_hourly
            )
            row[f"{market}_cluster_usd_h"] = round(cluster, 4)
            row[f"{market}_usd_per_1M_tokens"] = round(cluster / tokens_per_hour * 1e6, 2) if tokens_per_hour else None
        if a.slo_p95 is not None and row["p95_s"]:
            row["meets_slo"] = float(row["p95_s"]) <= a.slo_p95
        out.append(row)

    out.sort(key=lambda x: x["spot_usd_per_1M_tokens"] or float("inf"))
    cols = list(out[0]) if out else []
    print(f"prices: {prices['region']} fetched {prices['fetched_at']}  utilization={a.utilization}  agents={a.agents}")
    print(" | ".join(cols))
    for row in out:
        print(" | ".join(str(row.get(c, "")) for c in cols))
    if a.out and out:
        with open(a.out, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=cols)
            w.writeheader()
            w.writerows(out)


if __name__ == "__main__":
    main()
