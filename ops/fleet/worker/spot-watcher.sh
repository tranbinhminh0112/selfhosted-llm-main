#!/usr/bin/env bash
# spot-watcher.sh -- turn the EC2 spot interruption notice into a drain flag.
#
# Loop every 5 s: GET /latest/meta-data/spot/instance-action (IMDSv2). It is
# 404 for the whole life of the instance and 200 once AWS has scheduled a
# stop/terminate, ~2 minutes ahead. On 200: touch /run/llm/drain, which the
# worker nginx (nginx-worker.conf) turns into 503 for every NEW request, log ONE
# journal line, and keep polling. Deliberately no "undrain" and no exit: after
# the notice the instance stops regardless, and an operator's manual
# `rm /run/llm/drain` must not be fought by a re-touch every 5 s -- so the
# flag is only written on the FIRST 200 seen by this process.
#
# The rebalance recommendation (events/recommendations/rebalance) is logged
# once and does NOT drain: it is advisory, often hours early, and the hunter's
# spot-placement ranking already prefers healthier pools.
#
# Logs contain the action, its time, and the instance-id only -- never any
# request content (metrics-only policy). The journal is the only output.
set -uo pipefail

IMDS=http://169.254.169.254/latest
POLL_S="${GLM_WATCH_POLL_S:-5}"
TOKEN_TTL_S=21600                      # IMDS max; refreshed well before expiry
TOKEN_REFRESH_S="${GLM_WATCH_TOKEN_REFRESH_S:-300}"
RUNDIR=/run/llm
DRAIN_FLAG="$RUNDIR/drain"

log() { echo "spot-watcher: $*"; }

token=""; token_at=0
refresh_token() {
  local t
  # -f: a 4xx/5xx yields an empty token and we retry next loop, not a bad header.
  t="$(curl -sf -m 3 -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: $TOKEN_TTL_S" \
        "$IMDS/api/token" 2>/dev/null)" || t=""
  if [[ -n "$t" ]]; then token="$t"; token_at=$(date +%s); fi
}

# Prints the HTTP status; the body goes to the file given as $2.
imds_get() {
  curl -s -m 3 -o "$2" -w '%{http_code}' -H "X-aws-ec2-metadata-token: $token" "$IMDS/$1" 2>/dev/null || echo 000
}

# One value out of the tiny JSON body without depending on jq being installed.
json_field() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$2" | head -n1; }

mkdir -p "$RUNDIR"
body="$(mktemp)"; trap 'rm -f "$body"' EXIT
drained=0; rebalance_seen=0
instance_id=""

log "started; polling every ${POLL_S}s (drain flag: $DRAIN_FLAG)"
while :; do
  now=$(date +%s)
  if [[ -z "$token" || $(( now - token_at )) -ge "$TOKEN_REFRESH_S" ]]; then
    refresh_token
    if [[ -z "$token" ]]; then log "IMDS token unavailable; retrying in ${POLL_S}s"; sleep "$POLL_S"; continue; fi
    if [[ -z "$instance_id" && "$(imds_get meta-data/instance-id "$body")" == "200" ]]; then instance_id="$(cat "$body")"; fi
  fi

  if [[ "$drained" -eq 0 ]]; then
    code="$(imds_get meta-data/spot/instance-action "$body")"
    case "$code" in
      200)
        action="$(json_field action "$body")"; when="$(json_field time "$body")"
        touch "$DRAIN_FLAG"
        drained=1
        log "SPOT INTERRUPTION NOTICE: action=${action:-?} time=${when:-?} instance=${instance_id:-?} -- drain flag written, new requests now get 503"
        ;;
      404) ;;                                  # the normal case: no notice
      401) token="" ;;                         # token expired/invalid: refresh next loop
      *)   log "instance-action: unexpected HTTP $code (ignored)" ;;
    esac
  fi

  if [[ "$rebalance_seen" -eq 0 ]]; then
    code="$(imds_get meta-data/events/recommendations/rebalance "$body")"
    if [[ "$code" == "200" ]]; then
      rebalance_seen=1
      log "rebalance recommendation at $(json_field noticeTime "$body") instance=${instance_id:-?} -- advisory only, NOT draining"
    fi
  fi

  sleep "$POLL_S"
done
