#!/usr/bin/env bash
# find-capacity.sh -- where can we get a p5.48xlarge spot right now?
#
# Run it with AWS credentials that can read EC2. It makes exactly ONE
# get-spot-placement-scores call, on purpose: that API is capped at
# 10 DISTINCT CONFIGURATIONS PER 24 HOURS, and a "configuration" is the
# parameter set (instance types, target capacity, single-AZ flag) -- NOT the
# region list. So one call scoring twelve regions costs one of the ten;
# three calls fiddling with --target-capacity cost three. Decide the
# parameters once, ask once.
#
# describe-instance-type-offerings and describe-spot-price-history are NOT
# capped, so those run freely.
#
# Written after the second reclaim in two days (us-west-1 2026-09-21 out of
# capacity, us-east-2 2026-09-22 service-initiated stop at 10:02:24 GMT).
set -uo pipefail

TYPE=${TYPE:-p5.48xlarge}
API_REGION=${API_REGION:-ap-northeast-1}     # endpoint only; scoring is per --region-names

echo "=== 1. where is ${TYPE} even offered? (uncapped) ==="
CANDIDATES=()
for r in $(aws ec2 describe-regions --all-regions \
             --query 'Regions[?OptInStatus!=`not-opted-in`].RegionName' --output text); do
  n=$(aws ec2 describe-instance-type-offerings --region "$r" \
        --location-type availability-zone \
        --filters "Name=instance-type,Values=${TYPE}" \
        --query 'length(InstanceTypeOfferings)' --output text 2>/dev/null) || continue
  if [ "${n:-0}" -gt 0 ]; then
    printf '  %-16s %s AZ(s)\n' "$r" "$n"
    CANDIDATES+=("$r")
  fi
done
[ ${#CANDIDATES[@]} -eq 0 ] && { echo "no region offers ${TYPE}"; exit 1; }

echo
echo "=== 2. placement scores, ONE call, AZ-level (spends 1 of 10/24h) ==="
# --single-availability-zone matters: capacity is per-AZ, and a region-level
# score can look healthy while every individual AZ is tight. We launch one
# instance into one AZ, so score the thing we are actually going to do.
aws ec2 get-spot-placement-scores \
  --region "$API_REGION" \
  --instance-types "$TYPE" \
  --target-capacity 1 \
  --target-capacity-unit-type units \
  --single-availability-zone \
  --region-names "${CANDIDATES[@]}" \
  --query 'sort_by(SpotPlacementScores,&Score)[::-1].[Score,Region,AvailabilityZoneId]' \
  --output table

echo
echo "=== 3. current spot price in the top regions (uncapped) ==="
echo "  (score is capacity, NOT price -- a 10 at \$90/h is not a win)"
for r in "${CANDIDATES[@]}"; do
  aws ec2 describe-spot-price-history --region "$r" \
    --instance-types "$TYPE" --product-descriptions "Linux/UNIX" \
    --start-time "$(date -u +%Y-%m-%dT%H:%M:%S)" \
    --query "SpotPriceHistory[].[\`$r\`,AvailabilityZone,SpotPrice]" \
    --output text 2>/dev/null
done | sort -k3 -n | awk '{printf "  %-16s %-14s $%s/h\n", $1, $2, $3}'

cat <<'NOTE'

=== before you pick ===
  * LATENCY: the hub is in ap-northeast-1. Every request crosses the peering
    twice, so an AP region beats a US one for the same score. us-east-2 worked,
    but it was never free.
  * SAME-CIDR TRAP: default VPCs are 172.31.0.0/16 in EVERY region. The hub's
    route table already has a 172.31.0.0/16 route pointing at the OLD peering.
    You must `aws ec2 replace-route`, not `create-route` -- one table cannot
    hold two routes for the same prefix, and create-route fails with
    RouteAlreadyExists while everything still looks fine.
  * AMI: same DLAMI name, DIFFERENT id per region. Look it up by name, never
    copy the id across.
  * SCORE IS RELATIVE, not a promise. A 10 means "likely right now" and can be
    stale within the hour -- us-east-2 scored 9 the day before it was reclaimed.
NOTE
