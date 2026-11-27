#!/usr/bin/env bash
# restore-engine.sh -- bring the engine back after a STOP/START.
#
# WHY THIS EXISTS. /opt/dlami/nvme is instance store: a stop wipes the 476 GB
# checkpoint. /run is tmpfs: a stop wipes the readiness marker the vLLM unit
# gates on (ConditionPathExists). user-data on this hand-launched box is empty,
# so nothing re-runs the fleet bootstrap. Result before this unit: the box came
# back with a healthy nginx, no engine, and 502s until someone SSH'd in.
#
# Idempotent: a reboot (as opposed to a stop) keeps the NVMe, and this exits in
# seconds. Only ever starts the engine AFTER the checkpoint verifies.
#
#   restore-engine.sh            restore and START the engine (what systemd runs)
#   restore-engine.sh --check    verify only: never starts anything. Use this to
#                                test the script on a box whose engine is ALREADY
#                                RUNNING -- calling the start path there makes the
#                                new unit fight the live container for :8001 and
#                                for the GPUs.
set -uo pipefail
CHECK=0; [ "${1:-}" = "--check" ] && CHECK=1
PROFILE=hopper-deepseek-v41-tp8
CKPT=/opt/dlami/nvme/deepseek-v41-flash
MARKER=$CKPT/.download-complete
IMAGE=dsv41:flash-0909
HF_REPO=deepseek-ai/DeepSeek-V4.1-Flash
# Pinned COMMIT SHA, never a branch: two boots weeks apart must not quietly
# serve different weights.
HF_REV=dba1be0a40aa45a94ad051997016db3960a90277
log() { echo "restore-engine: $*"; }

# WHICH UNIT, AND WHICH GATE -- derived together, never hard-coded separately.
#
# The worker unit was renamed vllm-glm-worker@ -> vllm-worker@ in the repo. The
# box has BOTH files installed, and they gate on DIFFERENT paths: /run/glm/ for
# the old, /run/llm/ for the new. This script used to touch /run/glm and then
# start vllm-worker@ -- and a failed ConditionPathExists is a SILENT SKIP:
# `systemctl start` exits 0, the unit never runs, and this script reported
# success. Caught 2026-09-17, one evening before the first scheduled 08:45 start
# would have left the team with a dead endpoint and a green oneshot.
#
# So: pick the unit that exists (preferring the one in production), then read the
# gate out of THAT unit. The two cannot disagree again.
UNIT=""
for candidate in vllm-glm-worker vllm-worker; do
  if systemctl cat "${candidate}@${PROFILE}.service" >/dev/null 2>&1; then
    UNIT="${candidate}@${PROFILE}.service"
    break
  fi
done
[ -n "$UNIT" ] || { log "ERROR: no vLLM worker unit installed for profile $PROFILE"; exit 1; }
READY=$(systemctl cat "$UNIT" 2>/dev/null | sed -n 's/^ConditionPathExists=//p' | head -1)
READY=${READY//%i/$PROFILE}
[ -n "$READY" ] || { log "ERROR: $UNIT declares no ConditionPathExists to satisfy"; exit 1; }
log "unit=$UNIT gate=$READY"

mountpoint -q /opt/dlami/nvme || { log "ERROR: /opt/dlami/nvme is not a mountpoint"; exit 1; }
mkdir -p "$CKPT"

if [ -f "$MARKER" ] && [ -s "$CKPT/config.json" ] && [ -s "$CKPT/model.safetensors.index.json" ]; then
  log "checkpoint present ($(cat "$MARKER")) -- skipping download"
else
  log "checkpoint missing (instance store was wiped) -- pulling $HF_REPO@${HF_REV:0:12}"
  cat > /tmp/hf-dl.py <<'PYDL'
import os, sys
try:
    import hf_transfer  # noqa
except Exception:
    os.environ["HF_HUB_ENABLE_HF_TRANSFER"] = "0"
from huggingface_hub import snapshot_download
print(snapshot_download(repo_id=sys.argv[1], revision=sys.argv[2], local_dir=sys.argv[3],
                        max_workers=16, ignore_patterns=["*.pth","*.msgpack","*.h5","original/*"]))
PYDL
  t=$SECONDS
  docker run --rm --network host -v "$CKPT:/ckpt" -v /tmp/hf-dl.py:/dl.py:ro \
    -e HF_HOME=/ckpt/.hf-cache ${HF_TOKEN:+-e HF_TOKEN="$HF_TOKEN"} \
    --entrypoint python3 "$IMAGE" /dl.py "$HF_REPO" "$HF_REV" /ckpt || { log "ERROR: download failed"; exit 1; }
  for f in config.json model.safetensors.index.json; do
    [ -s "$CKPT/$f" ] || { log "ERROR: $f missing after download"; exit 1; }
  done
  echo "$(date -u +%FT%TZ) hf:$HF_REPO@$HF_REV" > "$MARKER"
  log "checkpoint restored in $((SECONDS-t))s ($(du -sh "$CKPT" | cut -f1))"
fi

# Mooncake master must be up before the engine: the connector retries 20x then
# dies, after a full weight load. Its container is --restart unless-stopped so it
# usually returns on its own; start it if not.
docker start mooncake_master >/dev/null 2>&1 || true

if [ "$CHECK" = 1 ]; then
  log "--check: checkpoint OK, gate NOT written, engine NOT started"
  log "--check: would touch $READY and start $UNIT"
  exit 0
fi

mkdir -p "$(dirname "$READY")"
touch "$READY"
log "starting $UNIT"
systemctl start "$UNIT"

# VERIFY, because `systemctl start` EXITS 0 WHEN A CONDITION FAILS. Without this
# the whole script is a no-op that reports success -- which is exactly the bug
# this file was rewritten to remove. A failed unit is alarmable; a green one that
# did nothing is not.
sleep 5
if ! systemctl is-active --quiet "$UNIT"; then
  log "ERROR: $UNIT is not active after start."
  log "  ConditionResult=$(systemctl show "$UNIT" -p ConditionResult --value 2>/dev/null)"
  log "  (ConditionResult=no means the gate $READY was not satisfied)"
  systemctl status "$UNIT" --no-pager 2>&1 | tail -15
  exit 1
fi

log "$UNIT active; waiting for /health (weight load is ~6 min)"
for i in $(seq 1 60); do
  h=$(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:8001/health 2>/dev/null)
  [ "$h" = 200 ] && { log "engine healthy after ~$((i*15))s"; exit 0; }
  systemctl is-active --quiet "$UNIT" || { log "ERROR: $UNIT died during weight load"; exit 1; }
  sleep 15
done
log "ERROR: engine still not healthy after 15 min"
exit 1
