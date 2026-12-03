#!/usr/bin/env python3
"""Minimal load generator for an OpenAI-compatible vLLM endpoint.

For each concurrency level it sends N requests and records latency percentiles
and generated tokens/s, appending one row per level to a CSV.

Usage:
  kubectl -n llm port-forward svc/vllm-cpu-predictor 8080:80 &
  export VLLM_API_KEY=$(kubectl -n llm get secret vllm-api-key -o jsonpath='{.data.api-key}' | base64 -d)
  python3 bench/loadtest.py --concurrency 1,2,4,8 --requests 40 --label baseline --out bench/results/baseline.csv

Through the NGINX tier (self-signed TLS):
  python3 bench/loadtest.py --base-url https://<nginx or NLB> --insecure ...

From inside the cluster (no port-forward, no laptop network in the path): bench/lib.sh run_load
"""
import argparse
import asyncio
import csv
import os
import statistics
import time
from pathlib import Path

import httpx

PROMPT = "Explain in three sentences why Kubernetes needs resource limits."


async def one_request(client, url, model, max_tokens):
    t0 = time.perf_counter()
    r = await client.post(url, json={"model": model, "prompt": PROMPT, "max_tokens": max_tokens, "temperature": 0})
    r.raise_for_status()
    elapsed = time.perf_counter() - t0
    tokens = r.json().get("usage", {}).get("completion_tokens", 0)
    return elapsed, tokens


async def run_level(base, key, model, concurrency, n, max_tokens, verify=True):
    headers = {"Authorization": f"Bearer {key}"}
    sem = asyncio.Semaphore(concurrency)
    results, errors = [], 0

    async with httpx.AsyncClient(base_url=base, headers=headers, timeout=300, verify=verify) as client:
        async def guarded():
            nonlocal errors
            async with sem:
                try:
                    results.append(await one_request(client, "/v1/completions", model, max_tokens))
                except Exception:
                    errors += 1

        t0 = time.perf_counter()
        await asyncio.gather(*(guarded() for _ in range(n)))
        wall = time.perf_counter() - t0

    lat = sorted(r[0] for r in results)
    toks = sum(r[1] for r in results)

    def pct(p):
        return lat[min(len(lat) - 1, int(p * len(lat)))] if lat else float("nan")

    return {
        "concurrency": concurrency,
        "ok": len(results),
        "errors": errors,
        "p50_s": round(statistics.median(lat), 3) if lat else None,
        "p95_s": round(pct(0.95), 3),
        "tokens_per_s": round(toks / wall, 2) if wall else None,
        "req_per_s": round(len(results) / wall, 3) if wall else None,
    }


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default=os.getenv("VLLM_URL", "http://127.0.0.1:8080"))
    ap.add_argument("--model", default=os.getenv("MODEL", "Qwen/Qwen2.5-0.5B-Instruct"))
    ap.add_argument("--concurrency", default="1,2,4,8")
    ap.add_argument("--requests", type=int, default=40)
    ap.add_argument("--max-tokens", type=int, default=128)
    ap.add_argument("--label", default="baseline", help="experiment name, e.g. threads-4-pinned")
    ap.add_argument("--out", default="bench/results/results.csv")
    ap.add_argument("--insecure", action="store_true",
                    help="skip TLS certificate verification (the lab NGINX uses a self-signed certificate)")
    a = ap.parse_args()

    key = os.environ["VLLM_API_KEY"]
    out = Path(a.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    new_file = not out.exists()

    with out.open("a", newline="") as f:
        w = None
        for c in map(int, a.concurrency.split(",")):
            row = {"label": a.label, **await run_level(a.base_url, key, a.model, c, a.requests, a.max_tokens, verify=not a.insecure)}
            print(row)
            if w is None:
                w = csv.DictWriter(f, fieldnames=list(row))
                if new_file:
                    w.writeheader()
            w.writerow(row)


if __name__ == "__main__":
    asyncio.run(main())
