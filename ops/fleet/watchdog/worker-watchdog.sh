#!/usr/bin/env bash
# worker-watchdog.sh -- notice that the worker did not come back, and say what to do.
#
# Runs on the HUB from a systemd timer, every 2 minutes.
#
# THE RISK THIS ADDRESSES. On 2026-09-22 AWS reclaimed the worker at 10:02:24.
# Everything downstream behaved: the spot watcher drained on the 2-minute notice,
# LiteLLM cooled the deployment on the first 503, and when Ohio capacity returned
# the persistent spot request restarted the SAME instance with the SAME private
# IP and restore-engine.sh brought it back unattended. ~23 minutes, 42 failed
# requests, two users.
#
# That went well because capacity came back. Had it not, the outage would have
# lasted until a human happened to notice -- which is unbounded, and is the only
# part of that incident that was actually dangerous. This bounds it.
#
# WHAT IT DOES NOT DO BY DEFAULT: spend money. LAUNCH=0 unless you set it, and
# even then it refuses without the IAM grant below. A watchdog that silently
# starts $20/h instances because a health check flapped is a worse failure than
# the one it prevents.
#
# REQUIRED FOR LAUNCH=1 (owner action, not yet done):
#   The hub runs as vd-dataplatform-transform, which has NO EC2 rights. Launching
#   needs: ec2:DescribeInstances, ec2:DescribeSpotPlacementScores,
#   ec2:RunInstances + ec2:CreateTags scoped to the glm-p5-worker launch
#   templates, and iam:PassRole for the worker profile. Until that exists this
#   script reports and recommends; it cannot act.
set -uo pipefail

STATE_DIR=${STATE_DIR:-/var/lib/glm-watchdog}
TEXTFILE=${TEXTFILE:-/opt/llmstack/prometheus-textfile/watchdog.prom}
WORKER=${WORKER:-172.31.0.246:8001}
GRACE_SECONDS=${GRACE_SECONDS:-900}      # 15 min: longer than a normal restart
# Hours (UTC) when the service is EXPECTED to be up. Outside them the box is
# normally off on purpose and a down worker is not an incident.
# Measured traffic runs 02:00-10:00 UTC (09:00-17:00 ICT) and the owner shuts the
# box down each evening -- 2026-09-21 11:38, 2026-09-22 11:13.
ACTIVE_START_UTC=${ACTIVE_START_UTC:-2}
ACTIVE_END_UTC=${ACTIVE_END_UTC:-11}
# touch this for planned daytime maintenance
QUIET_FILE=${QUIET_FILE:-/opt/llmstack/expected-down}
LAUNCH=${LAUNCH:-0}
MAX_LAUNCHES_PER_DAY=${MAX_LAUNCHES_PER_DAY:-2}
LT_NAME=${LT_NAME:-glm-p5-worker}

mkdir -p "$STATE_DIR" "$(dirname "$TEXTFILE")"
DOWN_SINCE="$STATE_DIR/down-since"
LAUNCH_LOG="$STATE_DIR/launches"

log() { echo "watchdog: $*"; }
# One clock reading per run. WATCHDOG_NOW (epoch seconds) exists for
# test-watchdog.sh, which has to exercise a morning and a night deterministically.
NOW_EPOCH=${WATCHDOG_NOW:-$(date -u +%s)}
now() { echo "$NOW_EPOCH"; }
# The describe-instances calls below are scoped to THIS worker by its private IP.
# Unscoped, any other glm-role=worker instance -- a stopped canary, a spare --
# could answer instead, and its "User initiated" could mask this one's reclaim.
WORKER_IP=${WORKER%%:*}

# --- 1. is the engine actually serving? -------------------------------------
# /health, not /metrics: the worker nginx passes /metrics through even while
# DRAINING, on purpose, so a draining worker still reports the truth to
# Prometheus. Watching /metrics would therefore call a draining worker healthy.
code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 8 "http://$WORKER/health" 2>/dev/null)
healthy=0; [ "$code" = "200" ] && healthy=1

if [ "$healthy" = 1 ]; then
  [ -f "$DOWN_SINCE" ] && log "recovered after $(( $(now) - $(cat "$DOWN_SINCE") ))s"
  rm -f "$DOWN_SINCE" "$STATE_DIR/ticks" "$STATE_DIR/quiet-noted"
  down_for=0
else
  [ -f "$DOWN_SINCE" ] || now > "$DOWN_SINCE"
  down_for=$(( $(now) - $(cat "$DOWN_SINCE") ))
  log "worker unhealthy (http=$code) for ${down_for}s"
fi

# --- 2. make it visible where the team already looks ------------------------
# CORRECTION, and it matters before anyone builds on this: Prometheus does NOT
# scrape .prom files. That is node_exporter's textfile collector, and this stack
# has no node_exporter (the fleet plan says so explicitly). So the file below is
# for humans and for a future node_exporter -- NOT a metric you can query today.
#
# The metric that IS live and already answers "is the worker down, and for how
# long" is Prometheus's own target health:
#
#     up{job="vllm"} == 0
#     (time() - (timestamp(up{job="vllm"} == 1) offset 1m))     # seconds down
#
# Alert on that, not on anything in this file. The watchdog's real output is the
# journal: the diagnosis and the ranked recovery commands below, which `up` can
# never give you.
# Written anyway: it costs nothing, it is the right shape for the day a
# node_exporter appears, and `cat`ing it during an incident beats a PromQL
# expression typed from memory.
tmp="$TEXTFILE.$$"
cat > "$tmp" <<EOF
# HELP glm_worker_up Engine /health returned 200.
# TYPE glm_worker_up gauge
glm_worker_up $healthy
# HELP glm_worker_down_seconds How long /health has been failing continuously.
# TYPE glm_worker_down_seconds gauge
glm_worker_down_seconds $down_for
# HELP glm_watchdog_grace_seconds Downtime tolerated before recovery is considered.
# TYPE glm_watchdog_grace_seconds gauge
glm_watchdog_grace_seconds $GRACE_SECONDS
EOF
mv "$tmp" "$TEXTFILE"

[ "$healthy" = 1 ] && exit 0
[ "$down_for" -lt "$GRACE_SECONDS" ] && {
  log "within the ${GRACE_SECONDS}s grace window -- a normal restart takes ~10 min"
  exit 0; }

# --- 2b. is this outage EXPECTED? ------------------------------------------
# THE BUG THIS FIXES, found by its own first night in production: the worker was
# shut down deliberately at 11:13 UTC on 2026-09-22 and this script logged
# "RECOVERY REQUIRED" every two minutes for 14.3 hours -- roughly 430 times --
# for a planned stop. Harmless with LAUNCH=0. With LAUNCH=1 it would have tried
# to buy a replacement box every night; the daily cap would have bounded the
# damage at two instances a night, not prevented it.
#
# A watchdog that cries wolf nightly is worse than no watchdog: it trains
# everyone, including its author, to ignore the one morning it is right.
hour=$(date -u -d "@$NOW_EPOCH" +%-H)
# " UTC" is spelled out on every parsed time. The hub's date is uutils
# coreutils, where -u does NOT make -d read its input as UTC -- it uses the
# local zone. The hub's zone happens to be UTC, so it would work there by
# accident and be 7 hours off on any machine in ICT (found writing the tests).
window_start=$(date -u -d "$(date -u -d "@$NOW_EPOCH" +%F) ${ACTIVE_START_UTC}:00 UTC" +%s)
expected_down=0
context=""
if [ -f "$QUIET_FILE" ]; then
  expected_down=1; why="$QUIET_FILE exists (planned maintenance)"
elif [ "$hour" -lt "$ACTIVE_START_UTC" ] || [ "$hour" -ge "$ACTIVE_END_UTC" ]; then
  expected_down=1; why="outside ${ACTIVE_START_UTC}:00-${ACTIVE_END_UTC}:00 UTC; the box is normally off overnight"
fi

# The stronger signal, once the hub has EC2 rights: AWS says "User initiated
# (<time>)" for a deliberate stop and "Service initiated (<time>)" for a spot
# reclaim.
#
# "User initiated" is NOT on its own a reason to stay quiet. The owner stops the
# box every evening, so every morning the reason still reads "User initiated
# (<last night>)" -- and it keeps reading that when the morning start fails on
# capacity or never fires, because a refused start changes no state. Honouring
# it unconditionally would silence exactly the failure this watchdog exists to
# catch. (Found in review, 2026-09-23: before the hub had EC2 rights the lookup
# failed and the clock rule escalated at 02:00; granting the rights would have
# made it go quiet all day.)
#
# So a person's stop only explains the outage if it happened TODAY, after the
# working window opened -- a deliberate daytime stop. One from before the window
# opened means the box should have been started again and was not.
if command -v aws >/dev/null 2>&1; then
  reason=$(aws ec2 describe-instances --region "${WORKER_REGION:-us-east-2}" \
             --filters "Name=tag:glm-role,Values=worker" "Name=private-ip-address,Values=$WORKER_IP" \
             --query 'Reservations[].Instances[].StateTransitionReason' \
             --output text 2>/dev/null)
  case "$reason" in
    *"User initiated"*)
      stop_at=$(printf '%s' "$reason" | sed -n 's/.*(\([0-9-]* [0-9:]*\) GMT).*/\1/p')
      stop_epoch=$(date -u -d "$stop_at UTC" +%s 2>/dev/null || echo 0)
      if [ -n "$stop_at" ] && [ "$stop_epoch" -ge "$window_start" ]; then
        expected_down=1; why="stopped by a person today at $stop_at UTC, inside the working window"
      elif [ "$expected_down" = 0 ]; then
        # Reported with the (backed-off) escalation below, not here: this branch
        # runs every tick of a morning outage.
        context="last stopped by a person at ${stop_at:-an unknown time} UTC, before today's window opened -- it should be back by now"
      fi;;
    *"Service initiated"*) expected_down=0; why="";;
  esac
fi

if [ "$expected_down" = 1 ]; then
  # Once per episode, not every tick.
  if [ ! -f "$STATE_DIR/quiet-noted" ]; then
    log "down ${down_for}s but EXPECTED -- $why. Not escalating."
    : > "$STATE_DIR/quiet-noted"
  fi
  exit 0
fi
rm -f "$STATE_DIR/quiet-noted"

# --- 3. past grace: diagnose before proposing anything ----------------------
# Escalate on the first tick past grace, then every 30th (~1 h), so a real
# incident is loud once and then steady rather than 430 identical lines.
ticks=$(( $(cat "$STATE_DIR/ticks" 2>/dev/null || echo 0) + 1 ))
echo "$ticks" > "$STATE_DIR/ticks"
if [ "$ticks" -ne 1 ] && [ $(( ticks % 30 )) -ne 0 ]; then
  exit 0
fi
log "DOWN ${down_for}s, past grace -- diagnosing (escalation #$ticks)"
[ -n "${context:-}" ] && log "  $context"
if ! command -v aws >/dev/null 2>&1; then
  log "  no aws cli on this host; cannot diagnose or act"
  exit 0
fi

state=$(aws ec2 describe-instances --region "${WORKER_REGION:-us-east-2}" \
          --filters "Name=tag:glm-role,Values=worker" "Name=private-ip-address,Values=$WORKER_IP" \
                    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
          --query 'Reservations[].Instances[].[InstanceId,State.Name,PrivateIpAddress]' \
          --output text 2>/dev/null)

if [ -n "$state" ]; then
  log "  existing worker(s): $state"
  case "$state" in
    *stopping*|*pending*)
      log "  IN TRANSITION -- do nothing. A persistent spot request with"
      log "  InstanceInterruptionBehavior=stop keeps the instance id AND the"
      log "  private IP, so it returns with no config change. Launching now"
      log "  would buy a second \$20/h box to solve a problem that is resolving."
      exit 0;;
    *stopped*)
      log "  STOPPED. AWS restarts a persistent spot instance when capacity"
      log "  returns; you cannot start it yourself. If this persists, capacity"
      log "  is gone in that AZ and the answer is to launch elsewhere."
      ;;
  esac
fi

# --- 4. recommend, and act only if explicitly allowed -----------------------
cat <<NOTE
watchdog: RECOVERY REQUIRED. Cheapest first:
watchdog:   # 0. retry START of the stopped worker, every minute. It is fully provisioned,
watchdog:   #    keeps its IP, and the hub already points at it -- 2026-09-24 it came back
watchdog:   #    this way 15 min after a failed morning start, with nothing to rewire.
watchdog:   id=\$(aws ec2 describe-instances --region ${WORKER_REGION:-us-east-2} \\
watchdog:        --filters Name=private-ip-address,Values=$WORKER_IP --query 'Reservations[].Instances[].InstanceId' --output text)
watchdog:   until aws ec2 start-instances --region ${WORKER_REGION:-us-east-2} --instance-ids "\$id"; do sleep 60; done
watchdog:   # 1. only if that keeps failing: where is capacity?
watchdog:   ops/fleet/migrate/find-capacity.sh      # ONE scores call, capped 10/24h
watchdog:   # prefer ap-northeast-1c when it scores: it is the hub's own AZ --
watchdog:   # no peering, no route replace, sub-ms RTT instead of ~150 ms
watchdog:   aws ec2 run-instances --region <R> --launch-template LaunchTemplateName=$LT_NAME \\
watchdog:     --subnet-id <public subnet in the winning AZ> --associate-public-ip-address
watchdog:   rsync -a --delete ops/ <box>:/tmp/repo-ops/ && ssh <box> 'sudo bash /tmp/repo-ops/fleet/migrate/provision-worker.sh'
watchdog:   ops/fleet/migrate/cutover-worker.sh     # api_base AND the Prometheus target
NOTE

if [ "$LAUNCH" != "1" ]; then
  log "LAUNCH=0 -- reporting only. Set LAUNCH=1 once the hub has EC2 rights."
  exit 0
fi

today=$(date -u +%F)
count=$(grep -c "^$today" "$LAUNCH_LOG" 2>/dev/null || echo 0)
if [ "$count" -ge "$MAX_LAUNCHES_PER_DAY" ]; then
  log "REFUSING: already launched $count time(s) today (cap $MAX_LAUNCHES_PER_DAY)."
  log "  Repeated launches mean something is wrong that a new box will not fix."
  exit 0
fi
log "LAUNCH=1 and under the daily cap -- would launch here."
log "  Not implemented: the new box still needs the stack. Hands-off recovery"
log "  needs the ops/ tarball in S3 and worker S3 read, so user-data can"
log "  provision without a laptop in the loop. Until then recovery is one"
log "  human command, which is a far smaller problem than not noticing."
echo "$today $(date -u +%T) would-launch" >> "$LAUNCH_LOG"
