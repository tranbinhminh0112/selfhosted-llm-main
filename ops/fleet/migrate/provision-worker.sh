#!/usr/bin/env bash
# provision-worker.sh -- turn a stock DLAMI into the serving worker, from the repo.
#
# Run ON the new instance, as root, from an rsync'd checkout:
#     rsync -a --delete ops/ ubuntu@<box>:/tmp/repo-ops/
#     ssh <box> 'sudo bash /tmp/repo-ops/fleet/migrate/provision-worker.sh'
#
# WHY NOT bootstrap.sh. bootstrap.sh is the real mechanism and should be fixed
# to be the real mechanism -- but it wants three things us-east-2 does not have
# on 2026-09-21: an S3 stack tarball, a glm-artifacts-bucket tag, and
# InstanceMetadataTags=enabled at launch (without which it reads every tag as a
# 404 and exits 0 as "not a worker" -- silent, and the worst possible failure
# during an outage). This installs the same files bootstrap installs, from the
# checkout instead of from S3, and leaves bootstrap.sh untouched for later.
#
# WHY NOT AN AMI COPY. That was the original plan and it was slower: a 200 GB
# cross-region copy behind a snapshot that was still pending. The repo turned
# out to hold every file the box needs, so there is nothing to copy -- the only
# thing the old disk had that the repo does not is the checkpoint, and that is
# re-pulled from HuggingFace either way.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)"   # the rsync'd ops/ root
PROFILE=hopper-deepseek-v41-tp8
STACK_ROOT=/opt/llmstack
RUNDIR=/run/llm
ACCOUNT=732453274469
ECR_HOME_REGION=ap-northeast-1
NGINX_IMAGE=nginx:1.27-alpine
NGINX_NAME=worker_nginx

log() { echo "provision: $*"; }
die() { log "ERROR: $*"; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"
[ -d "$HERE/fleet/worker" ] || die "expected an rsync'd ops/ tree at $HERE"

log "== 0. preconditions =="
systemctl is-active --quiet docker || systemctl start docker
for i in $(seq 1 60); do mountpoint -q /opt/dlami/nvme && break; sleep 5; done
mountpoint -q /opt/dlami/nvme || die "/opt/dlami/nvme is not mounted (dlami-nvme.service)"
nvidia-smi --query-gpu=count --format=csv,noheader | head -1 | grep -q '^[0-9]' || die "no GPUs visible"
log "  docker up, nvme mounted, $(nvidia-smi --list-gpus | wc -l) GPUs"

log "== 1. files =="
mkdir -p "$STACK_ROOT/profiles" "$STACK_ROOT/patches" "$RUNDIR"
install -m 0644 "$HERE/fleet/worker/profiles/$PROFILE.env"            "$STACK_ROOT/profiles/$PROFILE.env"
install -m 0644 "$HERE/box/patches/dsv41-0909/mooncake_store_scheduler.py" \
                "$STACK_ROOT/patches/mooncake_store_scheduler-dsv41-0909.py"
install -m 0644 "$HERE/box/patches/dsv41-0921/deepseek_v41_tokenizer.py" \
                "$STACK_ROOT/patches/deepseek_v41_tokenizer-dsv41-0921.py"
install -m 0644 "$HERE/fleet/worker/nginx-worker.conf"                "$STACK_ROOT/nginx-worker.conf"
install -m 0755 "$HERE/box/mooncake-master.sh"                        /usr/local/bin/mooncake-master.sh
install -m 0755 "$HERE/box/wait-for-vram.sh"                          /usr/local/bin/wait-for-vram.sh
install -m 0755 "$HERE/box/wait-for-mooncake-master.sh"               /usr/local/bin/wait-for-mooncake-master.sh
install -m 0755 "$HERE/fleet/worker/restore-engine.sh"                /usr/local/bin/restore-engine.sh
install -m 0755 "$HERE/fleet/worker/spot-watcher.sh"                  /usr/local/bin/spot-watcher.sh
install -m 0644 "$HERE/fleet/worker/restore-engine.service"           /etc/systemd/system/restore-engine.service
install -m 0644 "$HERE/fleet/worker/spot-watcher.service"             /etc/systemd/system/spot-watcher.service
install -m 0644 "$HERE/fleet/worker/vllm-worker@.service"             /etc/systemd/system/vllm-worker@.service
systemctl daemon-reload
log "  installed; unit=vllm-worker@ gate=$(sed -n 's/^ConditionPathExists=//p' /etc/systemd/system/vllm-worker@.service)"

# shellcheck disable=SC1090
set -a; . "$STACK_ROOT/profiles/$PROFILE.env"; set +a
: "${MOONCAKE_SEGMENT_SIZE:?profile did not set MOONCAKE_SEGMENT_SIZE}"
: "${LOCAL_IMAGE:?profile did not set LOCAL_IMAGE}"
: "${ECR_IMAGE:?profile did not set ECR_IMAGE}"

# EVERY PATCH_MOUNTS SOURCE MUST EXIST, AND MUST BE A FILE. Docker creates a
# DIRECTORY when a bind source is missing, mounts it over the target module, and
# the unit is Restart=always -- so a profile naming a patch this script forgot to
# install is an unattended crash loop, not an error. That is not hypothetical:
# the 0921 tokenizer patch was added to the profile on 09-22 while this script
# still installed only the 0909 one. Fail here, loudly, before anything starts.
log "== 1b. patch mounts =="
missing=0
for src in $(printf '%s\n' ${PATCH_MOUNTS:-} | sed -n 's/^\(\/[^:]*\):.*/\1/p'); do
  if [ -f "$src" ]; then
    log "  ok   $src"
  else
    log "  MISSING (would crash-loop the engine): $src"
    missing=$((missing + 1))
  fi
done
[ "$missing" = 0 ] || die "$missing PATCH_MOUNTS source(s) absent -- install them or drop them from the profile"

log "== 2. mooncake.json (segment $MOONCAKE_SEGMENT_SIZE x $TP) =="
python3 - "$HERE/box/mooncake.json" "$MOONCAKE_SEGMENT_SIZE" > /tmp/mooncake.json <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
cfg["global_segment_size"] = sys.argv[2]
print(json.dumps(cfg, indent=2))
PY
install -m 0644 /tmp/mooncake.json "$STACK_ROOT/mooncake.json"
grep -q "\"global_segment_size\": \"$MOONCAKE_SEGMENT_SIZE\"" "$STACK_ROOT/mooncake.json" \
  || die "mooncake.json did not take the segment size"
log "  $(grep global_segment_size "$STACK_ROOT/mooncake.json")"

log "== 3. image: ECR $ECR_HOME_REGION -> $LOCAL_IMAGE =="
if docker image inspect "$LOCAL_IMAGE" >/dev/null 2>&1; then
  log "  already present, skipping pull"
else
  REG="${ACCOUNT}.dkr.ecr.${ECR_HOME_REGION}.amazonaws.com"
  pulled=""
  # ECR first -- it is the pinned, immutable, ours-to-control copy. But the
  # worker's instance profile may not be allowed to read it (2026-09-21:
  # vd-dataplatform-transform has no ecr:BatchGetImage), so this is allowed to
  # fail and fall through rather than stranding the box with no engine.
  if aws ecr get-login-password --region "$ECR_HOME_REGION" \
       | docker login --username AWS --password-stdin "$REG" >/dev/null 2>&1 \
     && docker pull --quiet "$REG/$ECR_IMAGE" >/dev/null 2>&1; then
    docker tag "$REG/$ECR_IMAGE" "$LOCAL_IMAGE"; pulled="ECR $ECR_HOME_REGION"
  elif [ -n "${HUB_IMAGE:-}" ]; then
    log "  ECR unavailable to this role; falling back to the pinned Docker Hub digest"
    docker pull --quiet "$HUB_IMAGE" || die "Docker Hub pull failed ($HUB_IMAGE)"
    docker tag "$HUB_IMAGE" "$LOCAL_IMAGE"; pulled="Docker Hub (digest-pinned)"
  else
    die "no ECR access and no HUB_IMAGE in the profile"
  fi
  log "  pulled from $pulled"
fi
log "  $LOCAL_IMAGE = $(docker image inspect -f '{{.Id}}' "$LOCAL_IMAGE" | cut -c1-19)"

log "== 4. mooncake master =="
docker rm -f mooncake_master >/dev/null 2>&1 || true
MOONCAKE_IMAGE="$MOONCAKE_IMAGE" /usr/local/bin/mooncake-master.sh || die "mooncake master failed"
for i in $(seq 1 20); do timeout 2 bash -c 'exec 3<>/dev/tcp/172.17.0.1/50051' 2>/dev/null && break; sleep 2; done
timeout 2 bash -c 'exec 3<>/dev/tcp/172.17.0.1/50051' 2>/dev/null || die "master not answering on 172.17.0.1:50051"
log "  master answering"

log "== 5. worker nginx on the private IP =="
PRIVATE_IP=$(ec2metadata --local-ipv4 2>/dev/null || curl -s -m 3 \
  -H "X-aws-ec2-metadata-token: $(curl -sX PUT -m 3 http://169.254.169.254/latest/api/token \
      -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')" \
  http://169.254.169.254/latest/meta-data/local-ipv4)
[[ "$PRIVATE_IP" =~ ^172\.31\.[0-9]+\.[0-9]+$ ]] || die "unexpected private IP '$PRIVATE_IP'"
docker run --rm -v "$STACK_ROOT/nginx-worker.conf:/etc/nginx/nginx.conf:ro" "$NGINX_IMAGE" nginx -t \
  || die "nginx config rejected -- NOT replacing the listener"
docker rm -f "$NGINX_NAME" >/dev/null 2>&1 || true
docker run -d --name "$NGINX_NAME" --restart unless-stopped \
  -p "${PRIVATE_IP}:8001:8001" \
  -v "$STACK_ROOT/nginx-worker.conf:/etc/nginx/nginx.conf:ro" \
  -v "$RUNDIR:/drain:ro" \
  --log-opt max-size=10m --log-opt max-file=2 "$NGINX_IMAGE" >/dev/null || die "nginx failed to start"
log "  nginx on ${PRIVATE_IP}:8001"

log "== 6. spot watcher =="
systemctl enable -q --now spot-watcher.service && log "  $(systemctl is-active spot-watcher.service)"

log "== 7. checkpoint + engine (restore-engine does the pull, start and verify) =="
systemctl enable -q restore-engine.service
/usr/local/bin/restore-engine.sh || die "restore-engine failed -- see journalctl -u vllm-worker@$PROFILE"

log "== DONE =="
echo "  private IP : $PRIVATE_IP   <-- LiteLLM api_base"
curl -s -o /dev/null -m 10 -w "  engine direct  : %{http_code}\n" http://127.0.0.1:8001/health
curl -s -o /dev/null -m 10 -w "  through nginx  : %{http_code}\n" "http://${PRIVATE_IP}:8001/health"
