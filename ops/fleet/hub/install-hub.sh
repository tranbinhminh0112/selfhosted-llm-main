#!/usr/bin/env bash
# install-hub.sh -- put the fleet's hub-side pieces on the Tokyo box. Run from a
# checkout on the laptop: it scp's the files and applies them over ssh (llm.rs).
#
#   install-hub.sh                 stage everything, print what would change, do NOT touch running services
#   install-hub.sh --apply         also: docker compose up -d litellm prometheus (LiteLLM is RECREATED:
#                                  ~10-20 s where the proxy answers nothing -- pick the moment), start the hunter
#   FLEET_INFRA=path/to/fleet-infra.json   (terraform output -json fleet); required for --apply
#
# What it installs: /opt/llmstack/{litellm-config.yaml,docker-compose.yml,prometheus.yml,fleet.yaml,
# fleet-infra.json}, /usr/local/bin/{mooncake-master.sh,spot-hunter}, /opt/llmstack/hunter.py + venv,
# /etc/systemd/system/spot-hunter.service, /opt/llmstack/prometheus-targets/.
set -euo pipefail
HOST=${HOST:-llm.rs}; APPLY=0; [ "${1:-}" = "--apply" ] && APPLY=1
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
FLEET_YAML=${FLEET_YAML:-$REPO/ops/fleet/hub/fleet.canary.yaml}
FLEET_INFRA=${FLEET_INFRA:-}
[ "$APPLY" = 1 ] && [ -z "$FLEET_INFRA" ] && { echo "--apply needs FLEET_INFRA=<terraform output -json fleet>" >&2; exit 2; }
python3 -c "import yaml,sys;[yaml.safe_load(open(f)) for f in sys.argv[1:]]" \
  "$REPO/ops/box/litellm/litellm-config.yaml" "$REPO/ops/box/docker-compose.yml" "$REPO/ops/box/prometheus.yml" "$FLEET_YAML"
[ -n "$FLEET_INFRA" ] && python3 -c "import json,sys;d=json.load(open(sys.argv[1]));assert 'ap-northeast-1' in d, d.keys();print('fleet-infra regions:',list(d))" "$FLEET_INFRA"

S=/tmp/glm-hub-stage; ssh -o BatchMode=yes "$HOST" "rm -rf $S && mkdir -p $S"
scp -q "$REPO/ops/box/litellm/litellm-config.yaml" "$REPO/ops/box/docker-compose.yml" "$REPO/ops/box/prometheus.yml" \
       "$REPO/ops/box/mooncake-master.sh" "$REPO/ops/fleet/spot-hunter/hunter.py" "$REPO/ops/fleet/spot-hunter/requirements.txt" \
       "$REPO/ops/fleet/spot-hunter/spot-hunter.service" "$HOST:$S/"
scp -q "$FLEET_YAML" "$HOST:$S/fleet.yaml"
[ -n "$FLEET_INFRA" ] && scp -q "$FLEET_INFRA" "$HOST:$S/fleet-infra.json"
ssh -o BatchMode=yes "$HOST" "S=$S; APPLY=$APPLY; bash -s" <<'REMOTE'
set -euo pipefail
cd /opt/llmstack
echo "=== diff against the running config (- box, + repo) ==="
for f in litellm-config.yaml docker-compose.yml prometheus.yml; do diff -u "$f" "$S/$f" | head -60 || true; done
diff -u /usr/local/bin/mooncake-master.sh "$S/mooncake-master.sh" | head -20 || true
echo "=== hunter venv ==="
sudo -n python3 -m venv /opt/llmstack/hunter-venv >/dev/null
sudo -n /opt/llmstack/hunter-venv/bin/pip install -q -r "$S/requirements.txt"
sudo -n install -m 0755 "$S/hunter.py" /opt/llmstack/hunter.py
printf '#!/bin/sh\nexec /opt/llmstack/hunter-venv/bin/python3 /opt/llmstack/hunter.py "$@"\n' | sudo -n tee /usr/local/bin/spot-hunter >/dev/null
sudo -n chmod 0755 /usr/local/bin/spot-hunter
sudo -n install -m 0644 "$S/fleet.yaml" /opt/llmstack/fleet.yaml
sudo -n mkdir -p /opt/llmstack/prometheus-targets
[ -f "$S/fleet-infra.json" ] && sudo -n install -m 0644 "$S/fleet-infra.json" /opt/llmstack/fleet-infra.json
sudo -n install -m 0644 "$S/spot-hunter.service" /etc/systemd/system/spot-hunter.service
sudo -n install -m 0755 "$S/mooncake-master.sh" /usr/local/bin/mooncake-master.sh   # default image unchanged; safe now
sudo -n systemctl daemon-reload
echo "=== hunter dry-run (reads AWS with the instance role: fails until the profile is glm-fleet-hunter) ==="
/usr/local/bin/spot-hunter --config /opt/llmstack/fleet.yaml --dry-run 2>&1 | tail -15 || true
if [ "$APPLY" = 1 ]; then
  echo "=== APPLY: configs + recreate litellm/prometheus ==="
  sudo -n install -m 0644 "$S/litellm-config.yaml" /opt/llmstack/litellm-config.yaml
  sudo -n install -m 0644 "$S/prometheus.yml" /opt/llmstack/prometheus.yml
  sudo -n install -m 0644 "$S/docker-compose.yml" /opt/llmstack/docker-compose.yml
  sudo -n docker compose up -d litellm prometheus 2>&1 | tail -3
  for i in $(seq 1 24); do h=$(curl -s -o /dev/null -w %{http_code} -m 5 http://127.0.0.1:4000/health/liveliness); [ "$h" = 200 ] && break; sleep 5; done
  echo "litellm liveliness=$h after ~$((i*5))s; tcp_syn_retries in container: $(docker exec llmstack_litellm cat /proc/sys/net/ipv4/tcp_syn_retries)"
  curl -s -m 5 -o /dev/null -w "team endpoint %{http_code}\n" http://127.0.0.1:8000/nginx-health
  sudo -n systemctl enable --now spot-hunter.service; sleep 3; systemctl is-active spot-hunter.service
else
  echo "(staged only; re-run with --apply to recreate litellm/prometheus and start the hunter)"
fi
REMOTE
