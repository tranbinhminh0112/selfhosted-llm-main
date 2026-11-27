#!/usr/bin/env bash
# One-shot: clear the wedged engine AND fix the Mooncake lease race, in one
# ~10 minute window. Run ON THE BOX as ubuntu (sudo inside). Idempotent.
#
# WHY (2026-09-10): the master's 10 s KV lease is shorter than DRAM reads under
# load (p90 hit 18.8 s), the client cannot renew a lease, and evicted memory is
# reused -> a read can return another key's bytes with no error. One such block
# poisoned a session's GPU prefix cache (garbage from the first token, 10:11Z).
# Separately, stalled saves leave GPU blocks pinned by the connector's delayed
# free until kv_cache hits ~99% with nothing running -> requests wait for
# "capacity" forever (10:48Z, running=0 waiting=4). Neither self-recovers.
set -euo pipefail
log(){ echo "[$(date -u +%H:%M:%S)] $*"; }

log "1/6 stop engine (releases GPU blocks; ~30s)"
sudo systemctl stop vllm-glm.service

log "2/6 recreate mooncake_master with lease >> read latency, no eviction of pinned keys"
docker rm -f mooncake_master >/dev/null 2>&1 || true
docker run -d --name mooncake_master --restart unless-stopped --gpus all \
  -p 127.0.0.1:50051:50051 -p 172.17.0.1:50051:50051 \
  --entrypoint /usr/local/bin/mooncake_master glm53:sm120-v5 \
  -port 50051 -allocation_strategy local_first \
  -default_kv_lease_ttl=120s -allow_evict_soft_pinned_objects=false >/dev/null
sleep 4
# grep may match nothing this early; under pipefail that aborted the whole run on 2026-09-10.
(docker logs mooncake_master 2>&1 | grep -oE "default_kv_lease_ttl=[0-9]+|allow_evict_soft_pinned_objects=[01]" | tr "\n" " ") || true; echo

log "3/6 shrink the store: 4 x 128gb = 512 GB (was 768) so the model stays page-cached and the 90% watermark stops churning"
sudo cp -a /opt/llmstack/mooncake.json /opt/llmstack/mooncake.json.bak-20260910
sudo sed -i 's/"global_segment_size": "192gb"/"global_segment_size": "128gb"/' /opt/llmstack/mooncake.json
grep -o '"global_segment_size": "[^"]*"' /opt/llmstack/mooncake.json

log "4/6 engine unit: recompute on KV-load failure (safe only with the hybrid-KV scheduler patch mounted), and enable the prefix-cache flush route"
sudo cp -a /etc/systemd/system/vllm-glm.service /etc/systemd/system/vllm-glm.service.bak-20260910b
sudo python3 - <<'PY'
p="/etc/systemd/system/vllm-glm.service"; s=open(p).read(); changed=[]
old='--kv-transfer-config \'{"kv_connector":"MooncakeStoreConnector","kv_role":"kv_both"}\''
new='--kv-transfer-config \'{"kv_connector":"MooncakeStoreConnector","kv_role":"kv_both","kv_load_failure_policy":"recompute"}\''
if old in s: s=s.replace(old,new); changed.append("recompute")
elif "kv_load_failure_policy" in s: changed.append("recompute(already)")
else: raise SystemExit("kv-transfer-config anchor not found; refusing to guess")
if "VLLM_SERVER_DEV_MODE" not in s:
    a="    -e MOONCAKE_CONFIG_PATH=/mooncake.json \\\n"
    if s.count(a)!=1: raise SystemExit("env anchor not found")
    s=s.replace(a, a+"    -e VLLM_SERVER_DEV_MODE=1 \\\n"); changed.append("dev-mode(flush route)")
else: changed.append("dev-mode(already)")
assert "patches/scheduler.py" in s, "hybrid-KV scheduler patch mount missing -- recompute would crash the engine; abort"
open(p,"w").write(s); print("   unit:", ", ".join(changed))
PY
sudo systemd-analyze verify /etc/systemd/system/vllm-glm.service 2>&1 | grep -i vllm-glm || true
sudo systemctl daemon-reload

log "5/6 start engine (~9 min: weights + warmup)"
sudo systemctl reset-failed vllm-glm.service 2>/dev/null || true
sudo systemctl start vllm-glm.service
for i in $(seq 1 70); do
  if [ "$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8001/health)" = "200" ]; then log "engine healthy after ~$((i*10))s"; break; fi
  sleep 10
done

log "6/6 verify"
echo "   health:  $(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8001/health)   NRestarts=$(systemctl show vllm-glm.service -p NRestarts --value)"
echo "   flush route mounted (405 = yes): $(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8001/reset_prefix_cache)"
echo "   registered segments: $(docker logs --since 2m mooncake_master 2>&1 | grep -c 'mount' ) mount events; store: $(docker logs mooncake_master 2>&1 | grep -oE 'Mem Storage: [0-9.]+ GB / [0-9.]+ GB' | tail -1)"
curl -s -m 5 http://127.0.0.1:8001/metrics | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc)\{' | sed -E 's/^vllm:([a-z_]+)\{[^}]*\} /   \1 = /'
journalctl -u vllm-glm.service --no-pager --since "12 min ago" -o cat 2>/dev/null | grep -c "Failed to create client" | sed 's/^/   mooncake client failures since start: /'
