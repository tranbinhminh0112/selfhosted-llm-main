#!/usr/bin/env bash
# spot-scores.sh -- spot placement score (1-10) + current spot price for ONE instance
# type across every region and AZ the account can see, in one table.
#
#   AWS_PROFILE=rs ops/fleet/spot-scores.sh [p5.48xlarge] [target-capacity]
#
# GetSpotPlacementScores is a global, region-agnostic call: one request scores all
# regions; --single-availability-zone makes it per AZ. It returns AZ *ids*
# (apne1-az1), which are stable across accounts, so the script maps them to this
# account's AZ names and joins the latest spot price per AZ. Keep the parameters
# stable between runs: AWS allows 10 DISTINCT configurations (type set + capacity)
# per 24 h; identical repeats are unlimited. A score is a fulfilment likelihood,
# not a price -- read both columns.
set -euo pipefail
TYPE=${1:-p5.48xlarge}; CAP=${2:-1}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
aws ec2 get-spot-placement-scores --region us-east-1 \
  --instance-types "$TYPE" --target-capacity "$CAP" --target-capacity-unit-type units \
  --single-availability-zone --max-results 1000 \
  --query 'SpotPlacementScores[].[Region,AvailabilityZoneId,Score]' --output text > "$tmp/scores"
[ -s "$tmp/scores" ] || { echo "no scores returned for $TYPE (type not offered, or ec2:GetSpotPlacementScores denied)" >&2; exit 1; }
: > "$tmp/az"; : > "$tmp/price"
for r in $(cut -f1 "$tmp/scores" | sort -u); do
  aws ec2 describe-availability-zones --region "$r" \
    --query 'AvailabilityZones[].[ZoneId,ZoneName]' --output text | sed "s/^/$r\t/" >> "$tmp/az" || true
  aws ec2 describe-spot-price-history --region "$r" --instance-types "$TYPE" \
    --product-descriptions Linux/UNIX --start-time "$(date -u +%FT%TZ)" \
    --query 'SpotPriceHistory[].[AvailabilityZone,SpotPrice]' --output text >> "$tmp/price" || true
done
python3 - "$tmp" "$TYPE" "$CAP" <<'PY'
import sys, collections
d, typ, cap = sys.argv[1:4]
rows = [l.split("\t") for l in open(f"{d}/scores").read().splitlines() if l.strip()]
azname = {}
for l in open(f"{d}/az").read().splitlines():
    if l.strip():
        r, zid, zname = l.split("\t"); azname[(r, zid)] = zname
price = {}
for l in open(f"{d}/price").read().splitlines():
    if l.strip():
        az, p = l.split("\t"); price[az] = float(p)
out = []
for r, zid, score in rows:
    name = azname.get((r, zid), "?")
    p = price.get(name)
    out.append((int(score), -(p or 1e9), r, zid, name, p))
out.sort(reverse=True)
print(f"{typ}  capacity={cap}  (score desc, then cheapest)  {len(out)} AZs")
print(f"{'region':<16}{'az-id':<14}{'az':<18}{'score':>5}  {'spot $/h':>9}")
for score, _, r, zid, name, p in out:
    print(f"{r:<16}{zid:<14}{name:<18}{score:>5}  {('%.2f' % p) if p else '   n/a':>9}")
PY
