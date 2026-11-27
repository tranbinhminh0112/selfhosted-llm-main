#!/usr/bin/env bash
# mooncake-master.sh -- the ONE canonical way to (re)create the Mooncake master.
#
# The image comes from $MOONCAKE_IMAGE (set per profile by the fleet's
# bootstrap.sh; the Hopper profile runs the base image). The default is Tokyo's
# image, so on the hub this script behaves exactly as before (2026-09-12).
#
# It was a hand-started container with no definition anywhere until 2026-09-10,
# which is how it came to have no restart policy (stop/start killed it, vLLM
# crash-looped) and how a recreate on 2026-09-10 shipped without --gpus all
# (exit 127: libcuda.so.1 not found -- the binary links CUDA and only the NVIDIA
# runtime injects the library). Both are fixed here; do not run `docker run` by
# hand for this again.
#
# Flags:
#   -default_kv_lease_ttl=120s          reads hit 18.8 s p90; a lease shorter than
#                                       a read let evicted memory be reused mid-read
#                                       and served back as valid KV (garbage output)
#   -allow_evict_soft_pinned_objects=false   never evict what a request will read
#   -allocation_strategy local_first    unchanged from the original
# Store size is NOT set here: it is N TP workers x global_segment_size in
# /opt/llmstack/mooncake.json (128gb -> 512 GB on g7e, 1 TB on p5).
set -eu
MOONCAKE_IMAGE="${MOONCAKE_IMAGE:-glm53:sm120-v5}"
docker rm -f mooncake_master >/dev/null 2>&1 || true
docker run -d --name mooncake_master --restart unless-stopped --gpus all \
  -p 127.0.0.1:50051:50051 -p 172.17.0.1:50051:50051 \
  --entrypoint /usr/local/bin/mooncake_master "$MOONCAKE_IMAGE" \
  -port 50051 -allocation_strategy local_first \
  -default_kv_lease_ttl=120s -allow_evict_soft_pinned_objects=false
sleep 6
# Verification must not be able to abort the script: no pipefail, `|| true`.
echo "image  : $MOONCAKE_IMAGE"
echo "status : $(docker ps -a --filter name=mooncake_master --format '{{.Status}}')"
echo "flags  : $(docker logs mooncake_master 2>&1 | grep -oE 'default_kv_lease_ttl=[0-9]+|allow_evict_soft_pinned_objects=[01]' | tr '\n' ' ' || true)"
docker logs mooncake_master 2>&1 | grep -q "libcuda" && { echo "ERROR: libcuda missing -- --gpus all did not take effect" >&2; exit 1; } || true
