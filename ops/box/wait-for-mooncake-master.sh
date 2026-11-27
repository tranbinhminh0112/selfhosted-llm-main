#!/usr/bin/env bash
#
# wait-for-mooncake-master.sh -- block until the Mooncake master answers, and
# repair it if it is merely stopped.
#
# WHY THIS EXISTS
# mooncake.json points the connector at 172.17.0.1:50051. The master runs as its
# own container, NOT inside the vLLM container and NOT as a systemd unit. On
# 2026-09-10 the box was stopped and started; the master had restart=no, so it
# stayed Exited(143) and nothing brought it back. Every vLLM start then did this:
#
#   real_client.cpp:741 Failed to create client on port 13158, retry 16/20
#   ... 20 retries, engine dies, systemd restarts, 305 GiB reloaded, repeat
#
# After four cycles systemd hit StartLimitBurst and refused to start the unit at
# all -- "Start request repeated too quickly" -- so a transient missing
# dependency became a permanent outage needing a manual `reset-failed`.
#
# The master now has --restart unless-stopped, which covers the boot case. This
# script covers the ordering case: docker may not have brought it up yet when
# systemd reaches vllm-glm.
#
# FAILING FAST IS THE POINT. Exiting non-zero here costs one RestartSec (30s).
# Letting the unit proceed without a master costs a full ~5 minute weight load
# before it dies, which is what exhausted the start limit in the first place.
# This is the opposite of wait-for-vram.sh, which proceeds on timeout on
# purpose: there, proceeding degrades gracefully; here, it cannot work at all.
set -uo pipefail

# A profile whose engine carries no --kv-transfer-config has no connector and no
# master to wait for. systemd applies EnvironmentFile= to every Exec* line, so
# USE_MOONCAKE arrives here from the worker profile. Default 1: every profile
# that predates hopper-deepseek-v41-tp8.env uses the store, and defaulting to 0
# would turn this guard off everywhere it matters.
if [ "${USE_MOONCAKE:-1}" != "1" ]; then
  echo "wait-for-mooncake-master: USE_MOONCAKE=${USE_MOONCAKE:-1}, nothing to wait for"
  exit 0
fi

HOST="${MOONCAKE_MASTER_HOST:-172.17.0.1}"
PORT="${MOONCAKE_MASTER_PORT:-50051}"
CONTAINER="${MOONCAKE_MASTER_CONTAINER:-mooncake_master}"
TIMEOUT_S="${MOONCAKE_WAIT_TIMEOUT_S:-120}"
INTERVAL_S=3
REPAIR_AFTER_S="${MOONCAKE_REPAIR_AFTER_S:-15}"

log() { echo "wait-for-mooncake-master: $*"; }
reachable() { timeout 2 bash -c "exec 3<>/dev/tcp/${HOST}/${PORT}" 2>/dev/null; }

if reachable; then
  log "master already reachable at ${HOST}:${PORT}"
  exit 0
fi

log "master not reachable at ${HOST}:${PORT}; waiting up to ${TIMEOUT_S}s"
repaired=0
elapsed=0
while [ "$elapsed" -lt "$TIMEOUT_S" ]; do
  sleep "$INTERVAL_S"
  elapsed=$(( elapsed + INTERVAL_S ))

  if reachable; then
    log "master up after ${elapsed}s"
    exit 0
  fi

  # Give docker's own restart policy a chance first; only then intervene. If the
  # container exists but is stopped, start it -- that is the exact 2026-09-10
  # failure and it is trivially repairable. If it does not exist at all, do NOT
  # invent one here: its flags (-port 50051 -allocation_strategy local_first,
  # the dual port bindings) live in the container definition, and guessing them
  # wrong would produce a master that runs but serves the wrong thing.
  if [ "$repaired" -eq 0 ] && [ "$elapsed" -ge "$REPAIR_AFTER_S" ]; then
    repaired=1
    state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER" 2>/dev/null)"
    case "$state" in
      running) log "container is running but the port is not answering yet" ;;
      exited|created|paused)
        log "container is ${state}; starting it"
        if docker start "$CONTAINER" >/dev/null 2>&1; then
          log "started ${CONTAINER}"
        else
          log "ERROR: docker start ${CONTAINER} failed"
        fi ;;
      "") log "ERROR: no container named ${CONTAINER} -- recreate it before serving" ;;
      *)  log "container in unexpected state: ${state}" ;;
    esac
  fi
done

log "ERROR: master still unreachable at ${HOST}:${PORT} after ${TIMEOUT_S}s"
log "  vLLM cannot serve without it: MooncakeStoreConnector would retry 20x and die."
log "  Check: docker ps -a --filter name=${CONTAINER}"
exit 1
