#!/usr/bin/env bash
#
# Mirror the durable model weights from EBS onto the ephemeral NVMe stripe.
#
# EBS (/home/ubuntu/glm-5-3-flash) is the source of truth and survives a
# stop/start. The instance store does not: AWS hands back blank disks and
# dlami-nvme.service reformats them, so the working copy has to be rebuilt
# every boot. Serving reads it at NVMe speed instead of EBS speed.
#
# WHY THIS RUNS N RSYNCS INSTEAD OF ONE
# A single rsync could not exceed ~307 MB/s here, measured twice, eight minutes
# apart, while the volume is provisioned far higher. That ceiling is rsync's
# architecture, not the disk: even for a local copy rsync forks a sender and a
# receiver and pushes every byte through a pipe between them. One rsync is one
# pipe is one core's worth of copying. The model is ~72 files of ~5 GiB, so
# splitting the file list across N processes gives N independent pipes and lets
# the volume's real throughput show up.
#
# Do not "simplify" this back to one rsync because the destination is empty and
# a plain copy looks equivalent -- the parallelism IS the point, and at 345 GiB
# the difference is roughly 19 minutes versus 5.
set -euo pipefail

# Overridable so the copy can be exercised against a scratch target without
# touching the directory vLLM is actively serving from.
SRC="${SYNC_SRC:-/home/ubuntu/glm-5-3-flash}"
DST_ROOT="${SYNC_DST_ROOT:-/opt/dlami/nvme}"
DST="${SYNC_DST:-${DST_ROOT}/glm-5-3-flash}"

# 8 workers. Measured ceiling is ~2.1 GB/s aggregate off this volume and one
# rsync tops out near 307 MB/s, so ~7 streams saturate it; 8 leaves headroom
# without piling up contention. Raising this further does not help -- 4 parallel
# O_DIRECT readers already hit the volume limit.
JOBS="${SYNC_JOBS:-8}"

log() { echo "sync-model-to-nvme: $*"; }

if [[ ! -d "$SRC" ]]; then
  log "source $SRC does not exist; nothing to mirror"
  exit 0
fi

# Refuse to write unless the ephemeral volume is genuinely mounted. If
# dlami-nvme.service failed, /opt/dlami/nvme is just a directory on the root
# filesystem, and rsyncing 345 GiB into it would fill / and take the box down.
if ! mountpoint -q "$DST_ROOT"; then
  log "ERROR: $DST_ROOT is not a mountpoint - refusing to write to the root filesystem"
  exit 1
fi

mkdir -p "$DST"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Directory skeleton first. The workers use --files-from, which creates parent
# directories only for the files it is given; doing the tree up front keeps the
# workers independent and avoids two of them racing to mkdir the same path.
rsync -a -f'+ */' -f'- *' "${SRC}/" "${DST}/"

# File list, largest first. `split -n r/N` deals lines out round-robin, so a
# size-sorted list spreads the 5 GiB shards evenly instead of landing all of
# them on worker 1 while the others finish early and idle.
#
# The .cache exclude drops ~40 GiB of stale `hf download` bookkeeping that
# serving never reads. Here it is a find predicate rather than an rsync
# --exclude, because --files-from bypasses exclude rules entirely.
(cd "$SRC" && find . -type f ! -path './.cache/*' -printf '%s\t%P\n') \
  | sort -rn | cut -f2- > "${WORK}/all"

TOTAL_FILES=$(wc -l < "${WORK}/all")
if [[ "$TOTAL_FILES" -eq 0 ]]; then
  log "no files to copy"; exit 0
fi
[[ "$JOBS" -gt "$TOTAL_FILES" ]] && JOBS="$TOTAL_FILES"

split -n "r/${JOBS}" -d --additional-suffix=.list "${WORK}/all" "${WORK}/chunk."

log "syncing ${SRC} -> ${DST} (${TOTAL_FILES} files, ${JOBS} parallel workers)"
START=$(date +%s)

pids=()
for chunk in "${WORK}"/chunk.*.list; do
  rsync -a --files-from="$chunk" "${SRC}/" "${DST}/" &
  pids+=("$!")
done

# Collect every worker before deciding. Bailing on the first failure would leave
# the others writing into a directory the unit has already declared failed.
rc=0
for pid in "${pids[@]}"; do
  wait "$pid" || { rc=1; log "ERROR: worker pid $pid failed"; }
done
[[ "$rc" -eq 0 ]] || { log "ERROR: parallel copy failed"; exit 1; }

ELAPSED=$(( $(date +%s) - START ))
BYTES=$(du -sb "$DST" | cut -f1)
log "parallel copy: $((BYTES/1073741824)) GiB in ${ELAPSED}s ($((BYTES/1048576/(ELAPSED>0?ELAPSED:1))) MB/s)"

# Serial reconciliation pass. Everything is already copied, so this moves no
# data -- it exists to apply --delete (which --files-from cannot express) and to
# verify the mirror is exact. On 72 files it is a metadata walk, a few seconds.
log "reconciling (--delete, verify)"
rsync -a --info=stats1 --exclude='.cache/' --delete "${SRC}/" "${DST}/"

log "done: $(du -sh "$DST" | cut -f1) at ${DST} in $(( $(date +%s) - START ))s total"
