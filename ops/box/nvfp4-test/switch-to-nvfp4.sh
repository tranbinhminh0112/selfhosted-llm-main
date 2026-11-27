#!/usr/bin/env bash
# FP8 -> NVFP4 test switch. Refuses unless the NVFP4 tree on NVMe is complete.
# Empties the Mooncake store in between: both engines serve as "glm-5-3-flash",
# so KV blocks computed by FP8 weights would otherwise be LOADED by the NVFP4
# engine under the same keys -- a silent A/B confound.
set -eu
D=/opt/dlami/nvme/glm-5-3-flash-nvfp4
n=$(ls $D/model-*.safetensors 2>/dev/null | wc -l)
[ "$n" -eq 33 ] && [ -f $D/config.json ] && [ -f $D/model.safetensors.index.json ] || { echo "NVFP4 tree incomplete on NVMe ($n/33 shards) -- not touching FP8"; exit 1; }
pgrep -f "sync-model-to-nvme" >/dev/null && { echo "sync still running -- wait"; exit 1; }
echo "[$(date -u +%H:%M:%S)] stop FP8"; sudo systemctl stop vllm-glm.service
echo "[$(date -u +%H:%M:%S)] empty Mooncake store (recreate master)"; sudo bash /usr/local/bin/mooncake-master.sh | sed 's/^/   /'
echo "[$(date -u +%H:%M:%S)] start NVFP4"; sudo systemctl reset-failed vllm-glm-nvfp4.service 2>/dev/null || true; sudo systemctl start vllm-glm-nvfp4.service
for i in $(seq 1 66); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8001/health)" = "200" ] && { echo "[$(date -u +%H:%M:%S)] NVFP4 healthy after ~$((i*10))s"; break; }
  [ "$(systemctl is-active vllm-glm-nvfp4.service)" = "failed" ] && { echo "[$(date -u +%H:%M:%S)] NVFP4 unit FAILED -- see journalctl -u vllm-glm-nvfp4"; exit 2; }
  sleep 10
done
J="journalctl -u vllm-glm-nvfp4.service --no-pager -b -o cat"
echo "   backend : $($J | grep -oE "Using '[a-z_0-9]+' NvFp4 MoE backend" | head -1)"
echo "   KV      : $($J | grep -oE 'GPU KV cache size: [0-9,]+ tokens, Maximum concurrency for [0-9,]+ tokens per request: [0-9.]+x' | tail -1)"
echo "   KV mem  : $($J | grep -oiE '(reserved|available) [0-9.]+ GiB (memory )?for KV [Cc]ache[^,.]*' | tail -1)"
echo "   errors  : $($J | grep -cE 'ERROR|Traceback')"
