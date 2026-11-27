#!/usr/bin/env python3
"""Re-derive the per-token attribution rates from what the box ACTUALLY did.

Run ON the hub:  python3 derive-pricing.py --rate 20.23 --since 2026-09-21

WHY THIS EXISTS
---------------
The original rates were derived from PEAK THROUGHPUT -- "a fully utilised hour
reproduces the bill":

    input  = $/h / (12,023 prefill tok/s * 3600)
    output = $/h / ( 2,567 decode  tok/s * 3600)

That is only correct if the box is saturated. It is not: measured 2026-09-21/22
the attribution came to 1.91x the machine cost. Two compounding reasons.

1. THE PREFIX CACHE IS INVISIBLE TO PRICING. The engine serves 50-91% of input
   tokens from the prefix cache at near-zero marginal cost, but it reports
   `prompt_tokens_details.cached_tokens = 0` on every single response -- checked
   across 27,702 requests and 2.5e9 input tokens, all zero. So
   `cache_read_input_token_cost` is configured and NEVER FIRES, and a cached
   token is billed as if it had been prefilled from scratch.

2. THE BOX IS ~25% UTILISED. It runs ~8 h/day and spends most of that idle, so
   per-token rates set at saturation over-recover on a real day's traffic.

WHAT THIS COMPUTES INSTEAD
--------------------------
Rates such that, over the chosen window, attributed spend == the actual machine
bill. It keeps the out:in ratio (12,023/2,567 = 4.684), because that ratio is
the real relative scarcity of a decoded token versus a prefilled one -- only the
absolute level was wrong.

    Cin * (sum_in + 4.684 * sum_out) = hours * $/h

CAVEAT, AND IT IS NOT SMALL. This is attribution of a FIXED cost, so the rates
are only right for the usage mix they were derived from. Double the traffic on
the same 8 hours and attribution doubles while the bill does not. Re-run this
monthly, or whenever the instance type, the spot rate, or the usage shape moves.

A FAIRER FIX EXISTS, if vLLM can be made to report cached_tokens: the 10% cache
rate would then fire on its own and heavy-cache users would stop being subsidised
by light-cache ones. The plumbing is there (chat_completion/serving.py passes
`cached_tokens=num_cached_tokens`); something upstream of it reports 0. Worth
chasing before accepting a flat rescale as permanent.
"""
import argparse, json, subprocess, urllib.parse, urllib.request

RATIO = 12023 / 2567          # out:in, from measured prefill vs decode throughput
PROM = "http://127.0.0.1:9090/api/v1/query"
SQL_CONTAINER = "llmstack_litellm_db"


def usage(since):
    sql = (
        "SELECT COALESCE(sum(prompt_tokens),0), COALESCE(sum(completion_tokens),0), "
        "COALESCE(round(sum(spend)::numeric,2),0), count(*) "
        f"FROM \"LiteLLM_SpendLogs\" WHERE \"startTime\" > timestamp '{since}' "
        "AND metadata->>'status' IS DISTINCT FROM 'failure';"
    )
    out = subprocess.run(
        ["docker", "exec", SQL_CONTAINER, "psql", "-U", "litellm", "-d", "litellm", "-At", "-F", "|", "-c", sql],
        capture_output=True, text=True, check=True).stdout.strip()
    i, o, spend, n = out.split("|")
    return int(i), int(o), float(spend), int(n)


def up_hours(since):
    """Engine-up hours, from Prometheus. 15s scrapes, so samples*15/3600.

    The lookback MUST match the SQL window exactly. Rounding it to whole days
    was the first version's bug: `--since 2026-09-21` selects ~34 h of spend
    rows but [1d] of uptime, which divided 34 hours of tokens by 24 hours of
    machine time and reported 3.22x over-attribution instead of the true 1.91x.
    A denominator that quietly covers a different period than the numerator is
    the easiest way to produce a confident wrong number.
    """
    hours = _hours_since(since)
    expr = f'sum_over_time(up{{job="vllm"}}[{hours}h])'
    u = PROM + "?" + urllib.parse.urlencode({"query": expr})
    r = json.load(urllib.request.urlopen(u, timeout=25))["data"]["result"]
    if not r:
        raise SystemExit("no up{job=vllm} samples -- is the scrape target correct?")
    up = float(r[0]["value"][1]) * 15 / 3600
    if up > hours * 1.02:
        raise SystemExit(f"uptime {up:.1f}h exceeds the {hours}h window -- bad query")
    return up


def _hours_since(since):
    """Whole hours from `since` 00:00:00Z to now, rounded UP so nothing is clipped."""
    import datetime, math
    start = datetime.datetime.fromisoformat(since).replace(tzinfo=datetime.UTC)
    delta = datetime.datetime.now(datetime.UTC) - start
    return max(1, math.ceil(delta.total_seconds() / 3600))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rate", type=float, required=True,
                    help="$/h actually paid for the worker (check describe-spot-price-history)")
    ap.add_argument("--since", required=True, help="YYYY-MM-DD")
    ap.add_argument("--cur-in", type=float, default=5.38089e-07)
    ap.add_argument("--cur-out", type=float, default=2.520235e-06)
    a = ap.parse_args()

    tin, tout, attributed, n = usage(a.since)
    hours = up_hours(a.since)
    machine = hours * a.rate

    print(f"  window        since {a.since}   ({n:,} successful requests)")
    print(f"  engine up     {hours:.2f} h  x  ${a.rate}/h  =  ${machine:.2f} machine cost")
    print(f"  tokens        {tin:,} in / {tout:,} out")
    print(f"  attributed    ${attributed:.2f}   ->  {attributed/machine:.2f}x the bill")

    cin = machine / (tin + RATIO * tout)
    cout = cin * RATIO
    print(f"\n  === rates that reproduce the bill (out:in kept at {RATIO:.3f}) ===")
    print(f"  input_cost_per_token         {cin:.6e}   (${cin*1e6:.4f}/1M, {cin/a.cur_in:.2f}x current)")
    print(f"  output_cost_per_token        {cout:.6e}   (${cout*1e6:.4f}/1M, {cout/a.cur_out:.2f}x current)")
    print(f"  cache_read_input_token_cost  {cin*0.1:.6e}   (${cin*0.1*1e6:.4f}/1M -- NOTE: never fires today)")
    print(f"\n  check: {tin:,}*Cin + {tout:,}*Cout = ${tin*cin + tout*cout:.2f}  vs  ${machine:.2f}")
    print("\n  Put these in BOTH ops/box/litellm/litellm-config.yaml (litellm_params AND")
    print("  model_info) and ops/box/model_prices.json, under BOTH 'deepseek-v41-flash'")
    print("  and 'hosted_vllm/deepseek-v41-flash' -- a missing catalogue entry records")
    print("  $0 spend silently.")


if __name__ == "__main__":
    main()
