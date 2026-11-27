#!/usr/bin/env bash
# boot-with-rollback.sh -- test the NVFP4 engine with a HARD upper bound on downtime.
# Installed as /usr/local/bin/boot-with-rollback.sh.  Usage: [WATCHDOG_MIN=10] boot-with-rollback.sh [--force]
# Run it detached so the crash guard outlives the ssh session:
#   setsid nohup /usr/local/bin/boot-with-rollback.sh >/tmp/nvfp4-wrapper.log 2>&1 & tail -f /tmp/nvfp4-wrapper.log
#
# 2026-09-10: two NVFP4 boots failed (backend rejected at ~90 s, weight loader died at
# ~2.5 min), Restart=always then looped 5x and production was down 26 minutes. This
# script bounds that: a systemd timer armed BEFORE the switch runs rollback-to-fp8.sh
# on its own, and a guard stops the unit the moment it tries a second start.
# No pipefail: a no-match `grep` under pipefail aborted a production fix script on
# 2026-09-10. Informational pipelines are guarded with `|| true` instead.
set -eu
NV=vllm-glm-nvfp4.service; FP8=vllm-glm.service; WD=nvfp4-watchdog
LOG=/tmp/nvfp4-boot.log; CRASH_FLAG=/tmp/nvfp4-boot.crashed
# Watchdog sizing, from the journal (2026-09-11): a HEALTHY FP8 boot from warm NVMe takes
# ~6.5 min end to end (weights 23 s, then "init engine (profile, create kv cache, warmup
# model) took 343.80 s" -- CUDA-graph capture alone is 75 s). Both NVFP4 failures died
# inside 2.5 min. So the timer is NOT the fast path: the crash guard below stops a dead
# unit within ~10 s of it dying. The timer is the backstop for a HANG or a lost operator
# session, and must be longer than a good boot -- 4 min would have killed a healthy boot
# during graph capture. Marlin also repacks 288x45 experts at load, so give it headroom.
WATCHDOG_MIN=${WATCHDOG_MIN:-10}
FORCE=0; [ "${1:-}" = "--force" ] && FORCE=1
log() { echo "[$(date -u +%H:%M:%S)] $*"; }
health() { curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8001/health || true; }
watchdog_armed() { [ "$(systemctl is-active $WD.timer 2>/dev/null || true)" = "active" ]; }
GUARD_PID=""; SW_PID=""
cleanup() {  # kill ONLY PIDs we recorded: `pkill -f` has taken out the operator's own shell here.
  for p in $GUARD_PID $SW_PID; do kill "$p" 2>/dev/null || true; done
  if watchdog_armed; then log "NOTE: $WD.timer is still armed -- it will run rollback-to-fp8.sh by itself"; fi
}
trap cleanup EXIT

# Narrow summary only. The raw journal was 260 KB today; nobody reads that in an incident.
# --since limits it to THIS attempt, otherwise today's five crash-loop boots would be counted too.
summary() {
  J="journalctl -u $NV --no-pager -b -o cat --since=@$START_TS"  # epoch: no whitespace, $J is word-split
  log "boot summary ($NV, since $(date -u -d "@$START_TS" +%H:%M:%S) UTC)"
  echo "   backend    : $($J | grep -oE "Using '[A-Za-z_0-9]+' (NvFp4|Fp8) MoE backend" | tail -1 || true)"
  echo "   KV         : $($J | grep -oE 'GPU KV cache size: [0-9,]+ tokens, Maximum concurrency for [0-9,]+ tokens per request: [0-9.]+x' | tail -1 || true)"
  echo "   weights    : $($J | grep -oE 'Loading weights took [0-9.]+ seconds' | tail -1 || true)"
  echo "   errors     : $($J | grep -cE 'ERROR|Traceback' || true) lines matching ERROR|Traceback"
  echo "   exceptions :"; $J | grep -oE '[A-Za-z_]+(Error|Exception): .{0,200}' | sort -u | sed 's/^/      /' || true
}

# ---- 1. preflight: exit 0 = safe to boot. Non-zero => refuse without touching anything.
log "preflight: python3 /usr/local/bin/preflight.py --unit /etc/systemd/system/$NV"
if ! out=$(python3 /usr/local/bin/preflight.py --unit /etc/systemd/system/"$NV" 2>&1); then
  printf '%s\n' "$out" | sed 's/^/   /'; log "REFUSED by preflight -- no service was touched"; exit 1
fi
printf '%s\n' "$out" | sed 's/^/   /'

# ---- 2. idle gate: FP8 must be up (so a failed test costs only the test) AND idle
# (stopping FP8 kills in-flight requests; the Mooncake store is emptied at every switch).
[ "$(systemctl is-active $FP8)" = "active" ] && [ "$(health)" = "200" ] || { log "REFUSED: $FP8 is not active+healthy -- nothing to fall back to"; exit 1; }
inflight=$(curl -s -m 5 http://127.0.0.1:8001/metrics | grep -E '^vllm:num_requests_(running|waiting)[{ ]' || true)
busy=$(printf '%s\n' "$inflight" | awk 'NF { n++; if ($NF+0 != 0) b++ } END { if (n < 2) print "unknown"; else print b+0 }')
printf '%s\n' "$inflight" | sed 's/^/   /'
if [ "$busy" != "0" ]; then
  if [ "$FORCE" -eq 1 ]; then log "!!! --force: FP8 is NOT idle (busy=$busy) -- in-flight requests WILL be killed !!!"
  else log "REFUSED: FP8 not idle (busy=$busy; running+waiting must both be 0). Retry later or use --force"; exit 1; fi
fi

# ---- 3. announce the delta under test (the flags that differ between the two units)
log "ExecStart flags under test:"
for u in $FP8 $NV; do
  printf '   %-22s %s\n' "$u" "$(systemctl show "$u" -p ExecStart --value | grep -oE -- '--(moe-backend|kv-cache-memory)[ =][^ ;]+|--enable-expert-parallel' | tr '\n' ' ' || true)"
done
# Non-interactive sudo is required: `sudo -v` demands a tty even under NOPASSWD ("A terminal is
# required to authenticate", 2026-09-11 05:20), and this runs detached under setsid.
sudo -n true 2>/dev/null || { log "REFUSED: sudo needs a password/tty here -- the guard and rollback would block"; exit 1; }

# ---- 4. watchdog BEFORE the switch: if the experiment is not healthy in WATCHDOG_MIN it is
# rolled back by systemd, independent of this shell, this ssh session, or the operator.
sudo systemctl stop $WD.timer $WD.service 2>/dev/null || true; sudo systemctl reset-failed $WD.service 2>/dev/null || true
log "arm watchdog: sudo systemd-run --unit=$WD --on-active=${WATCHDOG_MIN}min --collect /usr/local/bin/rollback-to-fp8.sh"
sudo systemd-run --unit=$WD --on-active="${WATCHDOG_MIN}min" --collect /usr/local/bin/rollback-to-fp8.sh
systemctl list-timers --no-pager --all $WD.timer | sed 's/^/   /' || true
watchdog_armed || { log "REFUSED: $WD.timer is not active -- not switching without a watchdog"; exit 1; }

# ---- 6. crash-loop guard (concurrent). NRestarts>0 or SubState=auto-restart means the engine
# died once; stop it immediately so systemd cannot try again. It waits for the unit to
# actually start first so a stale count from an earlier loop cannot trip it.
rm -f "$CRASH_FLAG"
crash_guard() {
  until [ "$(systemctl is-active $NV 2>/dev/null || true)" != "inactive" ] && [ "$(systemctl is-active $NV 2>/dev/null || true)" != "failed" ]; do sleep 2; done
  while :; do
    nr=$(systemctl show $NV -p NRestarts --value 2>/dev/null || echo 0); sub=$(systemctl show $NV -p SubState --value 2>/dev/null || true)
    if [ "${nr:-0}" -gt 0 ] || [ "$sub" = "auto-restart" ]; then
      log "CRASH GUARD: NRestarts=$nr SubState=$sub -- stopping $NV so it cannot loop"
      sudo systemctl stop $NV || true; echo "NRestarts=$nr SubState=$sub" > "$CRASH_FLAG"; return 0
    fi
    sleep 10
  done
}
crash_guard & GUARD_PID=$!

# ---- 5. switch. switch-to-nvfp4.sh stops FP8, empties the Mooncake store (shared model name
# glm-5-3-flash: FP8 KV blocks must never be served by the NVFP4 engine), starts NVFP4 and
# polls health for up to 11 min -- longer than the watchdog ON PURPOSE: on failure the
# watchdog fires first. It runs as a child we can stop by PID; this shell blocks on it and
# breaks out as soon as the guard trips or the watchdog fires (the switch script would
# otherwise keep polling and eventually see FP8's own 200 on the same port as "success").
START_TS=$(date +%s)
log "switch: /usr/local/bin/switch-to-nvfp4.sh  (output -> $LOG)"
/usr/local/bin/switch-to-nvfp4.sh > >(tee "$LOG") 2>&1 & SW_PID=$!
while kill -0 "$SW_PID" 2>/dev/null; do
  if [ -f "$CRASH_FLAG" ] || ! watchdog_armed; then kill "$SW_PID" 2>/dev/null || true; break; fi
  sleep 5
done
wait "$SW_PID" && SW_RC=0 || SW_RC=$?; sleep 1  # let tee drain
kill "$GUARD_PID" 2>/dev/null || true; GUARD_PID=""

# ---- 7. success: NVFP4 active, health 200, no crash, watchdog still armed (i.e. it did not fire
# at the same moment) -- only then cancel the watchdog.
if [ "$SW_RC" -eq 0 ] && [ ! -f "$CRASH_FLAG" ] && watchdog_armed && [ "$(systemctl is-active $NV)" = "active" ] && [ "$(health)" = "200" ]; then
  sudo systemctl stop $WD.timer; sudo systemctl reset-failed $WD.service 2>/dev/null || true
  log "SUCCESS: NVFP4 healthy, watchdog cancelled. Back to FP8 later with: /usr/local/bin/rollback-to-fp8.sh"
  summary; exit 0
fi

# ---- 8. failure: make sure exactly ONE rollback runs (two concurrent mooncake-master recreates
# would be its own outage), then confirm FP8 is back.
log "FAILED: switch rc=$SW_RC crash=$([ -f "$CRASH_FLAG" ] && cat "$CRASH_FLAG" || echo none) watchdog=$(watchdog_armed && echo armed || echo fired)"
summary
sudo systemctl stop $WD.timer 2>/dev/null || true
if [ "$(systemctl is-active $WD.service 2>/dev/null || true)" = "active" ]; then
  log "watchdog rollback already running -- waiting for it (its own wait is up to 11 min)"
  while [ "$(systemctl is-active $WD.service 2>/dev/null || true)" = "active" ]; do sleep 10; done
else
  log "watchdog had not fired yet -- running rollback now"; /usr/local/bin/rollback-to-fp8.sh || true
fi
if [ "$(systemctl is-active $FP8)" = "active" ] && [ "$(health)" = "200" ]; then
  log "FP8 is back (active, health 200). Experiment failed -- see $LOG"; exit 2
fi
log "FP8 IS NOT BACK ($FP8: $(systemctl is-active $FP8 || true), health $(health)). Run by hand NOW:"
echo "   /usr/local/bin/rollback-to-fp8.sh"; exit 3
