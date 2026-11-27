#!/usr/bin/env bash
#
# wait-for-vram.sh -- block until the GPUs have actually released their memory.
#
# WHY THIS EXISTS
# `docker stop -t 60` returns when the container is gone, but CUDA memory is
# freed asynchronously by the driver as the worker processes are reaped. On a
# `systemctl restart` the replacement container can therefore start while the
# outgoing one still holds ~90 GiB per GPU. Observed on 2026-09-09 05:03:
#
#   expandable_segments: memory mapping failed with OOM on device 0 while
#   trying to map 20971520 bytes (free: 5701632, total: 101975851008)
#
# i.e. 5.7 MB free on a 97 GiB card. That start happened to survive because the
# allocator retried until the old process finished dying, but it is luck, not
# design: a slower reap would OOM the new engine outright.
#
# BEHAVIOUR
# Polls until every GPU reports less than THRESHOLD_MIB in use, or until
# TIMEOUT_S elapses. On timeout it PROCEEDS ANYWAY rather than failing the unit:
# vLLM's allocator does retry, and failing here would add a RestartSec penalty
# plus a full re-attempt on top of an already-slow recovery. The point is to
# remove the race in the common case, not to add a new way to refuse to start.
#
# Exits 0 in every non-fatal path so ExecStartPre never blocks the unit.
set -uo pipefail

THRESHOLD_MIB="${VRAM_FREE_THRESHOLD_MIB:-2000}"   # idle driver overhead is a few hundred MiB
TIMEOUT_S="${VRAM_WAIT_TIMEOUT_S:-180}"
INTERVAL_S=3

log() { echo "wait-for-vram: $*"; }

command -v nvidia-smi >/dev/null 2>&1 || {
  log "nvidia-smi not found; skipping wait"
  exit 0
}

deadline=$(( $(date +%s) + TIMEOUT_S ))
start=$(date +%s)

while :; do
  # One line per GPU, MiB in use. If the query fails at all (driver busy mid
  # teardown), treat it as "not drained yet" and retry rather than bailing.
  used="$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null)"
  if [[ -n "$used" ]]; then
    max=0
    while read -r m; do
      [[ "$m" =~ ^[0-9]+$ ]] || continue
      (( m > max )) && max=$m
    done <<< "$used"

    if (( max < THRESHOLD_MIB )); then
      log "GPUs drained after $(( $(date +%s) - start ))s (max ${max} MiB in use)"
      exit 0
    fi
  fi

  if (( $(date +%s) >= deadline )); then
    log "TIMEOUT after ${TIMEOUT_S}s; max ${max:-unknown} MiB still in use -- starting anyway"
    log "(if the engine then OOMs, something other than the old container holds VRAM:"
    log " check 'nvidia-smi' for stray processes before assuming a config problem)"
    exit 0
  fi

  sleep "$INTERVAL_S"
done
