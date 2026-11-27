#!/usr/bin/env bash
# NVFP4 -> FP8. Empties the Mooncake store for the same reason as the switch.
set -eu
echo "[$(date -u +%H:%M:%S)] stop NVFP4"; sudo systemctl stop vllm-glm-nvfp4.service || true
echo "[$(date -u +%H:%M:%S)] empty Mooncake store"; sudo bash /usr/local/bin/mooncake-master.sh | sed 's/^/   /'
echo "[$(date -u +%H:%M:%S)] start FP8"; sudo systemctl reset-failed vllm-glm.service 2>/dev/null || true; sudo systemctl start vllm-glm.service
for i in $(seq 1 66); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8001/health)" = "200" ] && { echo "[$(date -u +%H:%M:%S)] FP8 healthy after ~$((i*10))s"; exit 0; }
  sleep 10
done
echo "FP8 not healthy after 11 min -- investigate"; exit 2
