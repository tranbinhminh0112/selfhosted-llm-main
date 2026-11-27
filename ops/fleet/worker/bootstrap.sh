#!/usr/bin/env bash
# bootstrap.sh -- EC2 user-data for a GLM spot worker. Runs as root on EVERY boot.
#
# A worker is a stock Ubuntu DLAMI (base-oss-nvidia-driver-gpu) with nothing on
# it. This script turns it into a serving box from three artefacts the owner
# maintains once, in Tokyo: the S3 bucket (checkpoints/, stack/<sha>.tar.gz),
# the ECR images, and the instance tags. Steps, in order (each idempotent):
#
#   self-install   copy to /usr/local/bin/worker-bootstrap.sh + worker-bootstrap.service
#   tags           IMDSv2: instance-id, region, private IP, account, glm-* tags
#   docker/nvme    wait for docker and for the instance store at /opt/dlami/nvme
#   s5cmd          pinned static binary (sha256-checked), S3 mirror then GitHub
#   stack          stack/<key>.tar.gz -> /usr/local/bin, /opt/llmstack, systemd
#   profile        source /opt/llmstack/profiles/<glm-profile>.env, mooncake.json
#   image          ECR login + pull, retag as the name the unit uses
#   checkpoint     s5cmd sync S3 -> NVMe unless the download-complete marker is there
#   render         expanded ExecStart for preflight.py --unit and for humans
#   preflight      preflight.py --mode headers (gates the start when the profile says so)
#   mooncake       mooncake_master container (ops/box/mooncake-master.sh, image from $MOONCAKE_IMAGE)
#   nginx          drain-aware nginx on <private-ip>:8001 (recreated only on config change)
#   watcher        spot-watcher.service
#   vllm           vllm-worker@<profile>.service
#   health         wait <= 30 min for /health 200 through nginx, then tag glm-state=ready
#
# WHY EVERY BOOT. The checkpoint lives on instance store, which AWS hands back
# blank after a spot stop (InstanceInterruptionBehavior=stop keeps the instance
# ID, private IP and root EBS -- but not the NVMe). cloud-init runs user-data
# ONCE per instance, so step 1 installs this script as a oneshot unit that runs
# it again on every later boot. No cloud-config "always" trick needed in the
# launch template; a plain #!/bin/bash user-data is enough.
#
# LAUNCH TEMPLATE REQUIREMENTS (Terraform, plan item 2):
#   - MetadataOptions: HttpTokens=required (IMDSv2), InstanceMetadataTags=enabled.
#     Without the latter every tag read below is a 404 and the script exits 0
#     as "not a worker".
#   - instance profile glm-worker: s3:GetObject/ListBucket on the artefacts
#     bucket, ECR pull, ec2:CreateTags on self (glm-state), SSM core.
#   - tags: glm-role=worker, glm-profile=<profiles/*.env name>,
#     glm-artifacts-bucket=<bucket>, optional glm-stack=<tarball key>
#     (default stack/latest.tar.gz).
#
# STATE TAG (what the hunter reads): glm-state=booting at the start,
# ready on /health 200, failed:<step> on the first fatal error.
#
# LOGS: journal (SYSLOG_IDENTIFIER=worker-bootstrap) and /var/log/worker-bootstrap.log.
# Nothing here handles requests, so no request content can ever be logged
# (metrics-only policy). Informational pipelines are guarded with `|| true`:
# a no-match grep under pipefail aborted a production fix script on 2026-09-10.
#
# --dry-run prints every mutating command instead of running it. Off-box (no
# IMDS) it uses placeholders, and GLM_PROFILE / GLM_BUCKET / GLM_STACK_KEY /
# GLM_ROLE override the tags so any profile can be rendered from a laptop.
set -Eeuo pipefail
umask 022

# ---- constants ---------------------------------------------------------------
STACK_ROOT=/opt/llmstack
NVME=/opt/dlami/nvme
RUNDIR=/run/llm
LOG=/var/log/worker-bootstrap.log
SELF_BIN=/usr/local/bin/worker-bootstrap.sh
SELF_UNIT=/etc/systemd/system/worker-bootstrap.service
IMDS=http://169.254.169.254/latest
S5CMD_VERSION=2.3.0
# sha256 of s5cmd_2.3.0_Linux-64bit.tar.gz from the release's s5cmd_checksums.txt
# (cross-checked against a fresh download on 2026-09-12).
S5CMD_SHA256=de0fdbfa3aceae55e069ba81a0fc17b2026567637603734a387b2fca06c299b4
S5CMD_TARBALL="s5cmd_${S5CMD_VERSION}_Linux-64bit.tar.gz"
# Where the images were pushed from. A region without an ECR replica falls
# back to pulling from here (cross-region pull, slower, always works).
ECR_HOME_REGION=ap-northeast-1
NGINX_IMAGE=nginx:1.27-alpine
NGINX_NAME=worker_nginx
VLLM_CONTAINER=vllm_engine
HEALTH_TIMEOUT_S=1800
DEFAULT_STACK_KEY=stack/latest.tar.gz

usage() {
  cat <<USAGE
usage: $0 [--dry-run]
  --dry-run   print what would be done; mutating commands are echoed, not run.
              Off-box, GLM_PROFILE=<name> [GLM_BUCKET=.. GLM_STACK_KEY=..] select the profile.
USAGE
}

DRY_RUN=0
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $a" >&2; usage >&2; exit 2 ;;
  esac
done

# ---- logging: file + journal, once each ---------------------------------------
if [[ "$DRY_RUN" -eq 0 ]]; then
  [[ "$EUID" -eq 0 ]] || { echo "must run as root" >&2; exit 1; }
  if [[ -n "${JOURNAL_STREAM:-}" ]]; then
    exec > >(tee -a "$LOG") 2>&1            # stdout already IS the journal (worker-bootstrap.service)
  else
    exec > >(tee -a "$LOG" >(systemd-cat -t worker-bootstrap)) 2>&1   # user-data: cloud-init log + journal
  fi
  # user-data and worker-bootstrap.service can both fire on the first boot.
  mkdir -p /run/lock
  exec 9>/run/lock/worker-bootstrap.lock
  flock -n 9 || { echo "worker-bootstrap: another instance is running; exiting 0"; exit 0; }
fi

log()  { printf '[%s] worker-bootstrap: %s\n' "$(date -u +%FT%TZ)" "$*"; }
run()  { if [[ "$DRY_RUN" -eq 1 ]]; then echo "  + $*"; else log "+ $*"; "$@"; fi; }
have() { command -v "$1" >/dev/null 2>&1; }

STEP=start
T0=$SECONDS
step() { STEP="$1"; log "---- $1"; }
CHANGED=()

# The first fatal error tags the instance failed:<step> so the hunter can stop
# it after its 30 min budget instead of guessing; the exit code is preserved.
on_err() {
  local rc=$?
  trap - ERR
  log "FAILED in step '$STEP' (rc=$rc) -- see $LOG"
  tag_state "failed:${STEP}"
  exit "$rc"
}
trap on_err ERR

# install_file SRC DST [MODE] -- copy then rename, so a script or unit that is
# currently being read (this script, under the service) is replaced by a new
# inode rather than truncated in place. No-op when the content is identical.
install_file() {
  local src=$1 dst=$2 mode=${3:-0644}
  if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then return 0; fi
  if [[ "$DRY_RUN" -eq 1 ]]; then echo "  + install -m $mode $src $dst"; return 0; fi
  mkdir -p "$(dirname "$dst")"
  cp "$src" "$dst.tmp.$$" && chmod "$mode" "$dst.tmp.$$" && mv -f "$dst.tmp.$$" "$dst"
  log "installed $dst"
  CHANGED+=("$dst")
}
changed() { local f; for f in "${CHANGED[@]:-}"; do [[ "$f" == "$1" ]] && return 0; done; return 1; }

# ---- IMDSv2 facts ------------------------------------------------------------
step tags
ONBOX=1
TOKEN="$(curl -sf -m 5 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 3600' "$IMDS/api/token" 2>/dev/null || true)"
if [[ -z "$TOKEN" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then ONBOX=0; log "IMDS unreachable: dry-run with placeholder identity"
  else log "ERROR: no IMDSv2 token (IMDS disabled, or HttpPutResponseHopLimit too low?)"; exit 1; fi
fi
imds()     { curl -sf -m 5 -H "X-aws-ec2-metadata-token: $TOKEN" "$IMDS/$1"; }
imds_tag() { imds "meta-data/tags/instance/$1" 2>/dev/null || true; }   # 404 = missing OR tags-in-metadata disabled

if [[ "$ONBOX" -eq 1 ]]; then
  INSTANCE_ID="$(imds meta-data/instance-id)"
  REGION="$(imds meta-data/placement/region)"
  PRIVATE_IP="$(imds meta-data/local-ipv4)"
  ACCOUNT="$(imds dynamic/instance-identity/document | python3 -c 'import json,sys; print(json.load(sys.stdin)["accountId"])')"
else
  INSTANCE_ID=i-dryrun; REGION=ap-northeast-1; PRIVATE_IP=10.1.0.10; ACCOUNT=000000000000
fi
if [[ "$ONBOX" -eq 1 ]]; then
  ROLE="${GLM_ROLE:-$(imds_tag glm-role)}"
  PROFILE="${GLM_PROFILE:-$(imds_tag glm-profile)}"
  BUCKET="${GLM_BUCKET:-$(imds_tag glm-artifacts-bucket)}"
  STACK_KEY="${GLM_STACK_KEY:-$(imds_tag glm-stack)}"
else   # off-box dry-run: the env vars stand in for the tags
  ROLE="${GLM_ROLE:-worker}"; PROFILE="${GLM_PROFILE:-}"; BUCKET="${GLM_BUCKET:-vd-glm-artifacts}"; STACK_KEY="${GLM_STACK_KEY:-}"
fi
STACK_KEY="${STACK_KEY:-$DEFAULT_STACK_KEY}"
export AWS_DEFAULT_REGION="$REGION"

# tag_state VALUE -- glm-state on this instance. Never fatal: a missing
# ec2:CreateTags grant must not take a serving worker down, only its visibility.
tag_state() {
  local v; v="$(printf '%s' "$1" | tr -c 'A-Za-z0-9 _.:/=+@-' '_' | cut -c1-255)"
  if [[ "$ONBOX" -eq 0 ]]; then echo "  + (aws ec2 create-tags glm-state=$v)"; return 0; fi
  run aws ec2 create-tags --region "$REGION" --resources "$INSTANCE_ID" --tags "Key=glm-state,Value=$v" \
    || log "WARNING: could not tag glm-state=$v (IAM: ec2:CreateTags on self) -- the hunter will not see this state"
}

if [[ "$ROLE" != "worker" ]]; then
  log "glm-role tag is '${ROLE:-<unset>}', not 'worker': nothing to do." \
      "(If this IS a worker: enable InstanceMetadataTags in the launch template.)"
  exit 0
fi
[[ -n "$PROFILE" && -n "$BUCKET" ]] || { log "ERROR: tags glm-profile and glm-artifacts-bucket are required"; false; }
log "instance=$INSTANCE_ID region=$REGION ip=$PRIVATE_IP account=$ACCOUNT profile=$PROFILE bucket=$BUCKET stack=$STACK_KEY dry_run=$DRY_RUN"
tag_state booting

# ---- 1. self-install: make "every boot" true regardless of cloud-init ----------
step self-install
if [[ "$ONBOX" -eq 1 ]]; then
  # $0 is the cloud-init copy on the first boot and $SELF_BIN afterwards; a
  # `bash -c` or piped invocation has no file to install and is left alone.
  if [[ -f "$0" && "$(readlink -f "$0")" != "$SELF_BIN" ]]; then install_file "$0" "$SELF_BIN" 0755; fi
  unit_tmp="$(mktemp)"
  cat > "$unit_tmp" <<'UNIT'
[Unit]
Description=GLM worker bootstrap (re-runs the user-data bootstrap on every boot)
Documentation=file:///opt/llmstack/README-worker.md
# Everything it needs: network for IMDS/S3/ECR, docker, and the instance store.
# dlami-nvme.service "succeeds" even when it did nothing; the script checks
# the mountpoint itself.
After=network-online.target docker.service dlami-nvme.service
Wants=network-online.target docker.service dlami-nvme.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/worker-bootstrap.sh
# 190-350 GB checkpoint download + ~9 min engine boot + the 30 min health wait.
TimeoutStartSec=3h

[Install]
WantedBy=multi-user.target
UNIT
  install_file "$unit_tmp" "$SELF_UNIT" 0644; rm -f "$unit_tmp"
  if changed "$SELF_UNIT"; then run systemctl daemon-reload; fi
  run systemctl enable -q worker-bootstrap.service
fi

# ---- 2. docker + instance store ------------------------------------------------
step docker
if [[ "$ONBOX" -eq 1 ]]; then
  systemctl is-active --quiet docker || run systemctl start docker
  for _ in $(seq 1 40); do docker info >/dev/null 2>&1 && break; sleep 3; done
  docker info >/dev/null 2>&1 || { log "ERROR: docker not answering after 120s"; false; }
fi

step nvme
if [[ "$ONBOX" -eq 1 ]]; then
  # oneshot + RemainAfterExit: `start` blocks until the mount script is done and
  # is a no-op if it already ran. It exits 0 even on failure, hence the
  # mountpoint check -- writing 190 GB into a plain directory on / would fill
  # the root volume and take the box down.
  run systemctl start dlami-nvme.service
  mountpoint -q "$NVME" || { log "ERROR: $NVME is not a mountpoint -- instance store missing or dlami-nvme.service did nothing"; false; }
fi

# ---- 3. s5cmd (pinned, checksummed) -------------------------------------------
step s5cmd
if [[ "$(s5cmd version 2>/dev/null | grep -o "v${S5CMD_VERSION}" || true)" == "v${S5CMD_VERSION}" ]]; then
  log "s5cmd v${S5CMD_VERSION} present"
elif [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  + fetch s3://$BUCKET/tools/$S5CMD_TARBALL (fallback: github.com/peak/s5cmd v${S5CMD_VERSION}), sha256-check, install /usr/local/bin/s5cmd"
else
  tmp="$(mktemp -d)"
  # S3 mirror first so a boot never depends on GitHub; the owner uploads the
  # same release tarball to tools/ once. Either source is checksum-verified.
  if ! aws s3 cp --only-show-errors "s3://$BUCKET/tools/$S5CMD_TARBALL" "$tmp/$S5CMD_TARBALL" 2>/dev/null; then
    log "tools/$S5CMD_TARBALL not in the bucket; fetching from GitHub"
    curl -fsSL -m 180 -o "$tmp/$S5CMD_TARBALL" "https://github.com/peak/s5cmd/releases/download/v${S5CMD_VERSION}/${S5CMD_TARBALL}"
  fi
  echo "$S5CMD_SHA256  $tmp/$S5CMD_TARBALL" | sha256sum -c --quiet
  tar -xzf "$tmp/$S5CMD_TARBALL" -C "$tmp" s5cmd
  install_file "$tmp/s5cmd" /usr/local/bin/s5cmd 0755
  rm -rf "$tmp"
fi

# ---- 4. stack tarball ------------------------------------------------------------
step stack
STACK_DIR="$STACK_ROOT/stack"
if [[ "$DRY_RUN" -eq 1 && "$ONBOX" -eq 0 ]]; then
  echo "  + aws s3 cp s3://$BUCKET/$STACK_KEY -> $STACK_DIR, install bin/ patches/ profiles/ systemd/ nginx-worker.conf, daemon-reload"
else
  tmp="$(mktemp -d)"
  run aws s3 cp --only-show-errors "s3://$BUCKET/$STACK_KEY" "$tmp/stack.tar.gz"
  if [[ "$DRY_RUN" -eq 0 ]]; then
    rm -rf "$STACK_ROOT/stack.new"; mkdir -p "$STACK_ROOT/stack.new"
    tar -xzf "$tmp/stack.tar.gz" -C "$STACK_ROOT/stack.new" --strip-components=1
    rm -rf "$STACK_ROOT/stack.prev"
    [[ -d "$STACK_DIR" ]] && mv "$STACK_DIR" "$STACK_ROOT/stack.prev"   # last good copy, for diffing
    mv "$STACK_ROOT/stack.new" "$STACK_DIR"
    rm -rf "$tmp"
    STACK_VERSION="$(cat "$STACK_DIR/STACK_VERSION" 2>/dev/null || echo unknown)"
    log "stack $STACK_VERSION unpacked at $STACK_DIR"
    for f in "$STACK_DIR"/bin/*;                 do install_file "$f" "/usr/local/bin/$(basename "$f")" 0755; done
    for f in "$STACK_DIR"/patches/*;             do install_file "$f" "$STACK_ROOT/patches/$(basename "$f")"; done
    for f in "$STACK_DIR"/profiles/*.env;        do install_file "$f" "$STACK_ROOT/profiles/$(basename "$f")"; done
    for f in "$STACK_DIR"/systemd/*.service;     do install_file "$f" "/etc/systemd/system/$(basename "$f")"; done
    install_file "$STACK_DIR/nginx-worker.conf" "$STACK_ROOT/nginx-worker.conf"
    install_file "$STACK_DIR/STACK_VERSION"     "$STACK_ROOT/STACK_VERSION"
    [[ -f "$STACK_DIR/README.md" ]] && install_file "$STACK_DIR/README.md" "$STACK_ROOT/README-worker.md"
    run systemctl daemon-reload
  fi
fi
STACK_VERSION="${STACK_VERSION:-$(cat "$STACK_ROOT/STACK_VERSION" 2>/dev/null || echo unknown)}"

# ---- 5. profile ---------------------------------------------------------------------
step profile
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
PROFILE_ENV="$STACK_ROOT/profiles/$PROFILE.env"
[[ -f "$PROFILE_ENV" ]] || PROFILE_ENV="$HERE/profiles/$PROFILE.env"         # dry-run from the repo
[[ -f "$PROFILE_ENV" ]] || { log "ERROR: no profile '$PROFILE' (expected $STACK_ROOT/profiles/$PROFILE.env in the stack)"; false; }
set -a
# shellcheck disable=SC1090  # path is computed from the glm-profile tag
source "$PROFILE_ENV"
set +a
# USE_MOONCAKE defaults to 1: every profile that predates the DeepSeek one uses
# the Mooncake DRAM store, and a profile that silently skipped it would boot an
# engine whose --kv-transfer-config points at a master that is not there.
USE_MOONCAKE="${USE_MOONCAKE:-1}"
REQUIRED=(ECR_IMAGE LOCAL_IMAGE SERVED_MODEL_NAME CHECKPOINT MODEL_DIR_CONTAINER TP VLLM_ARGS)
[[ "$USE_MOONCAKE" == 1 ]] && REQUIRED+=(MOONCAKE_IMAGE MOONCAKE_SEGMENT_SIZE)
for v in "${REQUIRED[@]}"; do
  [[ -n "${!v:-}" ]] || { log "ERROR: $PROFILE_ENV does not set $v"; false; }
done
# mooncake.json is still written and still bind-mounted when USE_MOONCAKE=0 --
# docker would otherwise CREATE /opt/llmstack/mooncake.json as a directory and
# the engine would fail on a missing mount source. With no --kv-transfer-config
# in VLLM_ARGS nothing ever reads it, so the size here is arbitrary.
[[ "$USE_MOONCAKE" == 1 ]] || MOONCAKE_SEGMENT_SIZE="${MOONCAKE_SEGMENT_SIZE:-1gb}"
EXCLUDE_MTP_LAYER="${EXCLUDE_MTP_LAYER:-0}"; PREFLIGHT_GATE="${PREFLIGHT_GATE:-0}"
# s3 (default) keeps the original behaviour for any profile that still ships its
# weights through the bucket; hf pulls them straight from HuggingFace at boot.
CHECKPOINT_SOURCE="${CHECKPOINT_SOURCE:-s3}"
if [[ "$CHECKPOINT_SOURCE" == "hf" ]]; then
  for v in HF_REPO HF_REVISION; do
    [[ -n "${!v:-}" ]] || { log "ERROR: $PROFILE_ENV sets CHECKPOINT_SOURCE=hf but not $v"; false; }
  done
  # A branch name would silently change the served weights between launches.
  [[ "$HF_REVISION" =~ ^[0-9a-f]{40}$ ]] || { log "ERROR: HF_REVISION must be a 40-char commit sha, got '$HF_REVISION'"; false; }
fi
ECR_REGISTRY="${ACCOUNT}.dkr.ecr.${REGION}.amazonaws.com"
ECR_IMAGE_FULL="${ECR_REGISTRY}/${ECR_IMAGE}"
UNIT="vllm-worker@${PROFILE}.service"
CKPT_DIR="$NVME/$CHECKPOINT"
export ECR_REGISTRY ECR_IMAGE_FULL
log "profile $PROFILE: image $ECR_IMAGE_FULL -> $LOCAL_IMAGE, model $SERVED_MODEL_NAME, checkpoint $CKPT_DIR, TP=$TP, mooncake=$USE_MOONCAKE${USE_MOONCAKE:+ }$( [[ "$USE_MOONCAKE" == 1 ]] && echo "${MOONCAKE_SEGMENT_SIZE} x $TP" )"

# mooncake.json: Tokyo's file with the per-profile segment size. Written
# atomically; the vLLM unit bind-mounts it read-only.
MOONCAKE_TPL="$STACK_DIR/mooncake.json"; [[ -f "$MOONCAKE_TPL" ]] || MOONCAKE_TPL="$HERE/../../box/mooncake.json"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  + write $STACK_ROOT/mooncake.json from $MOONCAKE_TPL with global_segment_size=$MOONCAKE_SEGMENT_SIZE"
else
  tmp="$(mktemp)"
  python3 - "$MOONCAKE_TPL" "$MOONCAKE_SEGMENT_SIZE" > "$tmp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["global_segment_size"] = sys.argv[2]
print(json.dumps(d, indent=2))
PY
  install_file "$tmp" "$STACK_ROOT/mooncake.json"; rm -f "$tmp"
fi

# ---- 5b. patch mounts must EXIST, and must be FILES ---------------------------------
# Docker creates a DIRECTORY when a bind source is missing, mounts it over the
# target Python module, and vllm-worker@.service is Restart=always -- so a
# profile naming a patch this tarball did not ship is an unattended crash loop,
# not an error. Fail here, loudly, while the engine is still stopped.
#
# This is not hypothetical. The Makefile shipped GLM-era patch names until
# 2026-09-23 while the live profile mounted the DeepSeek ones, so any tarball
# built in that window would have crash-looped a fresh worker. The Makefile now
# refuses to build such a tarball; this is the second line of defence, on the
# box, where a hand-edited profile can still get it wrong.
# Ported from ops/fleet/migrate/provision-worker.sh, which grew it first.
step patch-mounts
if [[ "$DRY_RUN" -eq 1 ]]; then
  # Dry-run happens before step 4 has installed anything (and often off-box),
  # so assert the PROFILE'S INTENT is parseable rather than that the files are
  # on disk -- checking for absent files here would fail every dry run and
  # teach everyone to ignore this step.
  for src in $(printf '%s\n' ${PATCH_MOUNTS:-} | sed -n 's#^\(/[^:]*\):.*#\1#p'); do
    echo "  + would require $src to exist as a FILE before starting the engine"
  done
  [[ -n "${PATCH_MOUNTS:-}" ]] || echo "  + profile mounts no patches"
else
missing=0
for src in $(printf '%s\n' ${PATCH_MOUNTS:-} | sed -n 's#^\(/[^:]*\):.*#\1#p'); do
  if [[ -f "$src" ]]; then
    log "  ok   $src"
  else
    log "  MISSING (would crash-loop the engine): $src"
    missing=$((missing + 1))
  fi
done
if [[ "$missing" -ne 0 ]]; then
  log "ERROR: $missing PATCH_MOUNTS source(s) absent -- the stack tarball and the profile disagree"
  false
fi
fi

# ---- 6. image -----------------------------------------------------------------------
step image
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  + docker pull, first match wins, then docker tag -> $LOCAL_IMAGE:"
  echo "      1. ECR in-region      $ECR_IMAGE_FULL"
  echo "      2. ECR home region    ${ACCOUNT}.dkr.ecr.${ECR_HOME_REGION}.amazonaws.com/$ECR_IMAGE"
  echo "      3. Docker Hub digest  ${HUB_IMAGE:-<unset -- a fresh box has no other source>}"
  echo "      4. already on disk    $LOCAL_IMAGE"
else
  pull_from() {  # REGISTRY -- login + pull; returns non-zero if either fails
    local reg=$1
    local region; region="$(printf '%s' "$reg" | sed -n 's/^[0-9]*\.dkr\.ecr\.\([a-z0-9-]*\)\.amazonaws\.com$/\1/p')"
    aws ecr get-login-password --region "$region" | docker login --username AWS --password-stdin "$reg" >/dev/null \
      && docker pull --quiet "$reg/$ECR_IMAGE"
  }
  if pull_from "$ECR_REGISTRY"; then
    docker tag "$ECR_IMAGE_FULL" "$LOCAL_IMAGE"
  elif [[ "$REGION" != "$ECR_HOME_REGION" ]] && pull_from "${ACCOUNT}.dkr.ecr.${ECR_HOME_REGION}.amazonaws.com"; then
    log "pulled from the home region $ECR_HOME_REGION (no ECR replica in $REGION yet)"
    docker tag "${ACCOUNT}.dkr.ecr.${ECR_HOME_REGION}.amazonaws.com/$ECR_IMAGE" "$LOCAL_IMAGE"
  elif [[ -n "${HUB_IMAGE:-}" ]] && docker pull --quiet "$HUB_IMAGE" >/dev/null; then
    # The profile pins HUB_IMAGE to an amd64 CHILD digest on Docker Hub, so this
    # is the same immutable image ECR holds -- not "whatever the tag points at".
    #
    # This branch is why a fresh worker can start at all today: the instance
    # profile is vd-dataplatform-transform, which has no ecr:BatchGetImage, so
    # BOTH ECR attempts above fail on every new box. provision-worker.sh has had
    # this fallback since 2026-09-21; bootstrap.sh did not, which meant it would
    # have died at failed:image no matter how good the tarball was.
    log "WARNING: ECR unavailable in $REGION and $ECR_HOME_REGION; pulled the pinned Docker Hub digest"
    docker tag "$HUB_IMAGE" "$LOCAL_IMAGE"
  elif docker image inspect "$LOCAL_IMAGE" >/dev/null 2>&1; then
    log "WARNING: ECR pull failed; serving the image already on disk ($LOCAL_IMAGE)"
  else
    log "ERROR: cannot pull $ECR_IMAGE from $REGION or $ECR_HOME_REGION, HUB_IMAGE unset or unreachable, and no local $LOCAL_IMAGE"; false
  fi
  log "image $LOCAL_IMAGE = $(docker image inspect -f '{{.Id}}' "$LOCAL_IMAGE" | cut -c1-19)"
fi

# ---- 7. checkpoint ------------------------------------------------------------------
step checkpoint
MARKER="$CKPT_DIR/.glm-download-complete"
# Cheap and correct: the marker is written only after s5cmd returned 0 AND the two
# files every vLLM load needs are present. A reboot (not stop) keeps the NVMe,
# so this is what makes a reboot cost seconds instead of a 190 GB download.
if [[ -f "$MARKER" && -f "$CKPT_DIR/config.json" && -f "$CKPT_DIR/model.safetensors.index.json" ]]; then
  log "checkpoint present: $(cat "$MARKER")"
elif [[ "$DRY_RUN" -eq 1 ]]; then
  if [[ "$CHECKPOINT_SOURCE" == "hf" ]]; then
    echo "  + snapshot_download $HF_REPO revision=$HF_REVISION -> $CKPT_DIR (inside $LOCAL_IMAGE)"
  else
    echo "  + s5cmd sync --size-only --concurrency 32 's3://$BUCKET/checkpoints/$CHECKPOINT/*' $CKPT_DIR/"
  fi
  echo "    (then verify, exclude-mtp-layer=$EXCLUDE_MTP_LAYER, write marker)"
elif [[ "$CHECKPOINT_SOURCE" == "hf" ]]; then
  # HuggingFace direct. Measured 2026-09-16 on a p5.48xlarge: 476 GB in 1.8 min,
  # which is why the S3 copy of the weights was dropped (it cost ~$11/month per
  # region and was SLOWER). Two things this must not lose versus S3:
  #   * IMMUTABILITY -- an S3 prefix never changes under you, a HF branch does.
  #     HF_REVISION pins a commit sha; without it two workers launched weeks
  #     apart can serve different weights with nothing to show for it.
  #   * RATE LIMITS -- unauthenticated pulls are throttled and print a warning.
  #     HF_TOKEN (optional, from the worker's environment) lifts that; several
  #     workers relaunching together after an interruption is exactly the case.
  # Runs INSIDE the engine image so no python deps are needed on the host.
  mkdir -p "$CKPT_DIR"
  t=$SECONDS
  cat > /tmp/glm-hf-dl.py <<'PYDL'
import os, sys
from huggingface_hub import snapshot_download
try:
    import hf_transfer  # noqa
except Exception:
    os.environ["HF_HUB_ENABLE_HF_TRANSFER"] = "0"
print(snapshot_download(repo_id=sys.argv[1], revision=sys.argv[2], local_dir=sys.argv[3],
                        max_workers=16, ignore_patterns=["*.pth", "*.msgpack", "*.h5", "original/*"]))
PYDL
  run docker run --rm --network host \
    -v "$CKPT_DIR:/ckpt" -v /tmp/glm-hf-dl.py:/dl.py:ro \
    -e HF_HOME=/ckpt/.hf-cache ${HF_TOKEN:+-e HF_TOKEN="$HF_TOKEN"} \
    --entrypoint python3 "$LOCAL_IMAGE" /dl.py "$HF_REPO" "$HF_REVISION" /ckpt
  for f in config.json model.safetensors.index.json; do
    [[ -f "$CKPT_DIR/$f" ]] || { log "ERROR: $CKPT_DIR/$f missing after download -- wrong repo or revision"; false; }
  done
  log "checkpoint downloaded: $(du -sh "$CKPT_DIR" | cut -f1) in $((SECONDS - t))s"
  echo "$(date -u +%FT%TZ) hf:$HF_REPO@$HF_REVISION stack=$STACK_VERSION" > "$MARKER"
else
  mkdir -p "$CKPT_DIR"
  t=$SECONDS
  # sync, not cp: a boot that died mid-download resumes instead of starting
  # over. --size-only because S3 mtimes are upload times, never "newer".
  # --concurrency is parts per file; s5cmd's default 256 workers cover files.
  run s5cmd sync --size-only --concurrency 32 "s3://$BUCKET/checkpoints/$CHECKPOINT/*" "$CKPT_DIR/"
  for f in config.json model.safetensors.index.json; do
    [[ -f "$CKPT_DIR/$f" ]] || { log "ERROR: $CKPT_DIR/$f missing after sync -- wrong prefix or incomplete upload"; false; }
  done
  log "checkpoint synced: $(du -sh "$CKPT_DIR" | cut -f1) in $((SECONDS - t))s"
  echo "$(date -u +%FT%TZ) s3://$BUCKET/checkpoints/$CHECKPOINT stack=$STACK_VERSION" > "$MARKER"
fi
if [[ "$EXCLUDE_MTP_LAYER" == "1" && "$DRY_RUN" -eq 0 ]]; then
  # Idempotent, config-only, keeps .orig. The S3 copy is already patched; this
  # is the belt to that brace (the Tokyo EBS->NVMe sync once overwrote it).
  run python3 /usr/local/bin/exclude-mtp-layer.py "$CKPT_DIR"
fi
run mkdir -p "$NVME/engine-cache" "$RUNDIR"
# The unit's ConditionPathExists: tmpfs, so a blank NVMe after a stop can never
# pass it; written only now, after everything above verified.
if [[ "$DRY_RUN" -eq 1 ]]; then echo "  + touch $RUNDIR/checkpoint-$PROFILE.ready"; else touch "$RUNDIR/checkpoint-$PROFILE.ready"; fi

# ---- 8. rendered unit for preflight.py and humans ---------------------------------
step render
UNIT_TPL=/etc/systemd/system/vllm-worker@.service; [[ -f "$UNIT_TPL" ]] || UNIT_TPL="$HERE/vllm-worker@.service"
RENDERED="$STACK_ROOT/rendered/vllm-worker@${PROFILE}.service"
render_unit() {
  # Only the ExecStart block (up to the first line without a trailing "\"),
  # with %i and the profile variables expanded the way systemd expands them,
  # so preflight.py --unit sees the same argv the engine gets. Newlines inside
  # the values become spaces so the rendered command stays one continuation.
  local a="${VLLM_ARGS//$'\n'/ }" e="${VLLM_EXTRA_ENV//$'\n'/ }" p="${PATCH_MOUNTS//$'\n'/ }"
  printf '# RENDERED by worker-bootstrap.sh from %s + %s -- systemd does NOT read this file.\n# For: python3 /usr/local/bin/preflight.py --unit %s\n' "$UNIT_TPL" "$PROFILE_ENV" "$RENDERED"
  awk '/^ExecStart=/{p=1} p{print} p&&!/\\$/{exit}' "$UNIT_TPL" | sed "s/%i/$PROFILE/g" \
    | VLLM_ARGS="$a" VLLM_EXTRA_ENV="$e" PATCH_MOUNTS="$p" \
      envsubst '$CHECKPOINT $MODEL_DIR_CONTAINER $SERVED_MODEL_NAME $PATCH_MOUNTS $VLLM_EXTRA_ENV $LOCAL_IMAGE $VLLM_ARGS'
}
if have envsubst; then
  if [[ "$DRY_RUN" -eq 1 ]]; then echo "  + render $RENDERED:"; render_unit | sed 's/^/      /'
  else tmp="$(mktemp)"; render_unit > "$tmp"; install_file "$tmp" "$RENDERED"; rm -f "$tmp"; fi
else
  log "WARNING: envsubst (gettext-base) missing; no rendered unit, preflight must be run ad hoc"
fi

# ---- 9. preflight (host side, before the engine starts) -----------------------------
step preflight
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  + python3 /usr/local/bin/preflight.py --unit $RENDERED --mode headers   (gate=$PREFLIGHT_GATE)"
elif [[ -f "$RENDERED" ]]; then
  # --mode headers = config.json + safetensors headers on the host; the oracle
  # half needs the running container and runs after health (step verify).
  if python3 /usr/local/bin/preflight.py --unit "$RENDERED" --mode headers 2>&1 | sed 's/^/   /'; then
    log "preflight (headers): PASS"
  elif [[ "$PREFLIGHT_GATE" == "1" ]]; then
    log "ERROR: preflight refused the start (profile has PREFLIGHT_GATE=1)"; false
  else
    log "preflight (headers): FAILED but PREFLIGHT_GATE=0 for this profile -- continuing"
  fi
fi

# ---- 10. mooncake master --------------------------------------------------------------
step mooncake
if [[ "$USE_MOONCAKE" != 1 ]]; then
  log "profile sets USE_MOONCAKE=0 -- no master (this engine has no --kv-transfer-config)"
elif [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  + MOONCAKE_IMAGE=$MOONCAKE_IMAGE /usr/local/bin/mooncake-master.sh   (unless already running that image)"
else
  # Recreating the master empties the store; on a re-run under a live engine
  # that is a self-inflicted cache flush, so only touch it when it is not up.
  if [[ "$(docker inspect -f '{{.State.Running}} {{.Config.Image}}' mooncake_master 2>/dev/null || true)" == "true $MOONCAKE_IMAGE" ]]; then
    log "mooncake_master already running ($MOONCAKE_IMAGE)"
  else
    MOONCAKE_IMAGE="$MOONCAKE_IMAGE" run /usr/local/bin/mooncake-master.sh
  fi
fi

# ---- 11. worker nginx ------------------------------------------------------------------
step nginx
NGINX_CONF="$STACK_ROOT/nginx-worker.conf"; [[ -f "$NGINX_CONF" ]] || NGINX_CONF="$HERE/nginx-worker.conf"
conf_sha="$(sha256sum "$NGINX_CONF" | cut -c1-64)"
nginx_run=(docker run -d --name "$NGINX_NAME" --restart unless-stopped
           --label "conf_sha256=$conf_sha"
           -p "${PRIVATE_IP}:8001:8001"
           -v "$STACK_ROOT/nginx-worker.conf:/etc/nginx/nginx.conf:ro"
           -v "$RUNDIR:/drain:ro"
           --log-opt max-size=10m --log-opt max-file=2
           "$NGINX_IMAGE")
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  + ${nginx_run[*]}   (only if missing, not running, or conf sha $conf_sha changed; nginx -t first)"
else
  cur="$(docker inspect -f '{{.State.Running}} {{index .Config.Labels "conf_sha256"}}' "$NGINX_NAME" 2>/dev/null || true)"
  if [[ "$cur" == "true $conf_sha" ]]; then
    log "nginx up with the current config"
  else
    # Validate before replacing: a bad config would leave the worker with NO
    # listener, which the hunter reads as dead and the instance gets stopped.
    docker run --rm -v "$NGINX_CONF:/etc/nginx/nginx.conf:ro" "$NGINX_IMAGE" nginx -t 2>&1 | sed 's/^/   /'
    run docker rm -f "$NGINX_NAME" >/dev/null 2>&1 || true
    run "${nginx_run[@]}" >/dev/null
    log "nginx (re)created on ${PRIVATE_IP}:8001, conf $conf_sha"
  fi
fi

# ---- 12. spot watcher --------------------------------------------------------------------
step watcher
run systemctl enable -q spot-watcher.service
if changed /usr/local/bin/spot-watcher.sh || changed /etc/systemd/system/spot-watcher.service; then
  run systemctl restart spot-watcher.service
else
  run systemctl start spot-watcher.service
fi

# ---- 13. vLLM ----------------------------------------------------------------------------------
step vllm
run systemctl enable -q "$UNIT"
if [[ "$DRY_RUN" -eq 0 ]] && systemctl is-active --quiet "$UNIT"; then
  # A re-run on a live worker must never bounce the engine (~9 min outage for
  # this box). Stack changes to the unit/profile ship via a hunter stop/start
  # or an explicit `systemctl restart` by an operator.
  log "$UNIT already active -- not restarting it"
else
  run systemctl reset-failed "$UNIT" 2>/dev/null || true
  run systemctl start "$UNIT"
fi

# ---- 14. health -> ready -----------------------------------------------------------------------
step health
HEALTH_URL="http://${PRIVATE_IP}:8001/health"       # through the worker nginx: proves the whole path the hub uses
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  + wait <= ${HEALTH_TIMEOUT_S}s for $HEALTH_URL = 200, then tag glm-state=ready glm-stack-version=$STACK_VERSION"
else
  deadline=$((SECONDS + HEALTH_TIMEOUT_S)); last_log=0
  while :; do
    code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$HEALTH_URL" || true)"
    [[ "$code" == "200" ]] && break
    st="$(systemctl is-active "$UNIT" 2>/dev/null || true)"
    if [[ "$st" == "failed" ]]; then
      log "ERROR: $UNIT is failed (start limit hit?) -- journalctl -u $UNIT"; STEP=vllm-unit-failed; false
    fi
    if (( SECONDS >= deadline )); then log "ERROR: no /health 200 after ${HEALTH_TIMEOUT_S}s (unit $st)"; STEP=health-timeout; false; fi
    if (( SECONDS - last_log >= 60 )); then log "waiting: health=$code unit=$st $((deadline - SECONDS))s left"; last_log=$SECONDS; fi
    sleep 15
  done
  log "healthy: $HEALTH_URL = 200 after $((SECONDS - T0))s total"
fi

step verify
if [[ "$DRY_RUN" -eq 0 && -f "$RENDERED" ]]; then
  # Full preflight now that the container exists (oracle half runs inside it).
  # Informational: the engine is already serving; a FAIL here is a finding for
  # the README, not a reason to take a healthy worker down.
  if python3 /usr/local/bin/preflight.py --unit "$RENDERED" --container "$VLLM_CONTAINER" 2>&1 | sed 's/^/   /'; then
    log "preflight (full): PASS"
  else
    log "preflight (full): FAIL (informational; gate=$PREFLIGHT_GATE)"
  fi
fi

step ready
if [[ "$ONBOX" -eq 1 ]]; then
  run aws ec2 create-tags --region "$REGION" --resources "$INSTANCE_ID" --tags "Key=glm-stack-version,Value=$STACK_VERSION" \
    || log "WARNING: could not tag glm-stack-version"
fi
tag_state ready
log "READY profile=$PROFILE ip=$PRIVATE_IP:8001 stack=$STACK_VERSION image=$LOCAL_IMAGE in $((SECONDS - T0))s"
