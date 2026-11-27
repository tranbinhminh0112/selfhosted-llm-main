#!/usr/bin/env bash
# push-artifacts.sh -- upload what a worker needs. Run ON THE HUB (or any box that
# has the image), on every image or stack change.
#
#   ECR  deepseek-v41:0909  <- vllm/vllm-openai@sha256:4f3c8bcf... (8.05 GiB compressed)
#   S3   tools/s5cmd_2.3.0_Linux-64bit.tar.gz  (mirror, sha256-checked by bootstrap)
#        stack/stack-<sha>.tar.gz + stack/latest.tar.gz
#
# NO CHECKPOINTS. Changed 2026-09-16: DeepSeek-V4.1-Flash's 476 GB comes straight
# from HuggingFace at boot (measured 1.8 min on a p5 -- faster than an S3 sync and
# ~$11/month/region cheaper), pinned to a commit sha in the worker profile. See
# CHECKPOINT_SOURCE=hf in ops/fleet/worker/profiles/hopper-deepseek-v41-tp8.env.
# The retired GLM profiles still declare CHECKPOINT_SOURCE=s3; reviving one means
# restoring its `aws s3 sync` here (git history has it).
#
# Needs credentials with s3:PutObject on the bucket and ECR push on the repo:
# no box role has them, so run with a temporary profile/keys in the environment.
# Every step is resumable; re-run freely.
#   push-artifacts.sh [--stack dist/stack-<sha>.tar.gz] [--skip-images] [--regions "a b"]
set -euo pipefail
BUCKET=${BUCKET:-vd-glm-artifacts}; REGION=${REGION:-ap-northeast-1}
ACCOUNT=${ACCOUNT:-732453274469}
REGIONS=${REGIONS:-"ap-northeast-1 us-west-1"}
STACK=""; SKIP_IMG=0
while [ $# -gt 0 ]; do case "$1" in
  --stack) STACK=$2; shift 2;; --skip-images) SKIP_IMG=1; shift;;
  --regions) REGIONS=$2; shift 2;;
  *) echo "usage: $0 [--stack FILE] [--skip-images] [--regions \"a b\"]" >&2; exit 2;; esac; done
log() { echo "[$(date -u +%H:%M:%S)] $*"; }
aws sts get-caller-identity --query Arn --output text | sed 's/^/creds: /'

# The image is pinned to the amd64 CHILD MANIFEST digest, not the tag: the Docker
# Hub tag `deepseekv41-flash-0909` is a multi-arch INDEX and it moves.
#
# WHY imagetools AND NOT docker push -- all four of these were tried on 2026-09-16
# (docker 29.7.2, containerd image store) and only the last works:
#   docker push <ecr-ref>                     -> "found but does not provide any platform"
#   docker push --platform linux/amd64 <ref>  -> "does not provide the specified platform"
#   docker tag vllm/vllm-openai@sha256:4f3c... -> "No such image" (the local store
#        exposes ONLY the index digest; `docker image inspect ... RepoDigests`
#        shows sha256:00d577a6..., never the child)
#   docker tag 4f3c8bcf6328 <ref>             -> parsed as a REPO NAME
# imagetools copies registry-to-registry and never touches the local store.
# Re-derive the child digest after an image bump with:
#   docker buildx imagetools inspect vllm/vllm-openai:<tag>
DS_AMD64=${DS_AMD64:-sha256:4f3c8bcf6328305b8cb6f61146dbfa125b0b04ae98eef3d091019ec30f564a9b}
DS_TAG=${DS_TAG:-deepseek-v41:0909}

if [ "$SKIP_IMG" = 0 ]; then
  for r in $REGIONS; do
    REG="$ACCOUNT.dkr.ecr.$r.amazonaws.com"
    log "ecr login $REG"
    aws ecr get-login-password --region "$r" | docker login --username AWS --password-stdin "$REG" >/dev/null
    log "copy vllm/vllm-openai@${DS_AMD64:0:19}... -> $REG/$DS_TAG"
    docker buildx imagetools create --tag "$REG/$DS_TAG" "vllm/vllm-openai@$DS_AMD64"
    # Verification needs ecr:GetDownloadUrlForLayer, which a push-only policy
    # often omits; do not fail the run on it.
    docker buildx imagetools inspect "$REG/$DS_TAG" --format '{{.Manifest.MediaType}} {{.Manifest.Digest}}' 2>/dev/null \
      | sed 's/^/  in ecr: /' || log "  (cannot read back: add ecr:GetDownloadUrlForLayer to verify)"
  done
fi

# s5cmd mirror: bootstrap still installs it (sha256 pinned there) even though the
# DeepSeek profile no longer syncs weights with it.
T=s5cmd_2.3.0_Linux-64bit.tar.gz
if ! aws s3 ls "s3://$BUCKET/tools/$T" >/dev/null 2>&1; then
  log "mirror $T"; curl -fsSL -o "/tmp/$T" "https://github.com/peak/s5cmd/releases/download/v2.3.0/$T"
  echo "de0fdbfa3aceae55e069ba81a0fc17b2026567637603734a387b2fca06c299b4  /tmp/$T" | sha256sum -c -
  aws s3 cp --only-show-errors "/tmp/$T" "s3://$BUCKET/tools/$T"
fi

if [ -n "$STACK" ]; then
  sha=$(basename "$STACK" .tar.gz); sha=${sha#stack-}
  log "stack $STACK -> stack/stack-$sha.tar.gz + stack/latest.tar.gz"
  aws s3 cp --only-show-errors "$STACK" "s3://$BUCKET/stack/stack-$sha.tar.gz"
  aws s3 cp --only-show-errors "s3://$BUCKET/stack/stack-$sha.tar.gz" "s3://$BUCKET/stack/latest.tar.gz"
fi
log "done"; aws s3 ls "s3://$BUCKET/" --recursive --summarize | tail -2
