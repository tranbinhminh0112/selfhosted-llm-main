#!/usr/bin/env bash
# cutover-worker.sh <new-private-ip> <new-instance-id> <new-region>
#
# Repoint the Tokyo hub at a worker in a new region. Everything here is
# hub-side and reversible; the AWS-side moves (AMI, peering, routes, schedules)
# are listed at the end for the owner to run, because they need the grant.
#
# WHY A SCRIPT. The 2026-09-16 GLM->DeepSeek cutover changed the model in three
# places and missed the fourth, and every team key 403'd. A region move touches
# MORE places than that did. This does the hub-side ones atomically and prints
# the rest as a checklist rather than trusting anyone to remember them.
set -uo pipefail
IP="${1:?usage: cutover-worker.sh <new-private-ip> <new-instance-id> <new-region>}"
IID="${2:?missing instance id}"
REGION="${3:?missing region}"
CFG=/opt/llmstack/litellm-config.yaml
OLD_IP_RE='172\.31\.3\.254'

[[ "$IP"  =~ ^172\.31\.[0-9]+\.[0-9]+$ ]] || { echo "refusing: '$IP' is not a 172.31.x.x private IP"; exit 1; }
[[ "$IID" =~ ^i-[0-9a-f]{8,17}$ ]]        || { echo "refusing: '$IID' is not an instance id"; exit 1; }

echo "== hub-side: LiteLLM api_base -> $IP =="
if ! sudo -n grep -q "$OLD_IP_RE" "$CFG"; then
  if sudo -n grep -q "$IP" "$CFG"; then
    echo "  already points at $IP -- nothing to do"
  else
    echo "  !! neither the old IP nor $IP is in $CFG; look before editing"; sudo -n grep -n api_base "$CFG"; exit 1
  fi
else
  sudo -n cp -a "$CFG" "$CFG.bak-cutover-$(date -u +%Y%m%dT%H%M%SZ)"
  sudo -n sed -i "s/$OLD_IP_RE/$IP/g" "$CFG"
  echo "  rewrote $(sudo -n grep -c "$IP" "$CFG") reference(s)"
fi
sudo -n grep -n "api_base" "$CFG"

echo "== reachability BEFORE restarting anything =="
code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://$IP:8001/health" 2>/dev/null)
echo "  http://$IP:8001/health -> $code"
if [ "$code" != 200 ]; then
  echo "  !! worker not reachable from Tokyo yet. Peering route or SG, most likely."
  echo "     The config is updated; re-run the restart below once /health is 200:"
  echo "       ssh llm.rs 'sudo docker restart llmstack_litellm'"
  exit 1
fi

echo "== restarting litellm (bind-mounted config is NOT re-read without it) =="
sudo -n docker restart llmstack_litellm >/dev/null
for i in $(seq 1 30); do
  h=$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:4000/health/liveliness 2>/dev/null)
  [ "$h" = 200 ] && break; sleep 2
done
echo "  liveliness=$h"
curl -s -o /dev/null -m 5 -w "  team endpoint %{http_code}\n" http://127.0.0.1:8000/nginx-health

cat <<CHECKLIST

== STILL TO DO, owner-run (each of these has bitten us before) ==

0. PROMETHEUS -- the worker IP lives in TWO places on this hub, and this script
   only changes LiteLLM's. /opt/llmstack/prometheus.yml has its own static
   target, so Grafana goes blank while the endpoint serves happily (2026-09-21).
     sudo sed -i "s|OLD_IP:8001|$IP:8001|; s|box: 'p5-OLD'|box: 'p5-NEW'|" \\
       /opt/llmstack/prometheus.yml
     sudo docker compose -f /opt/llmstack/docker-compose.yml up -d --force-recreate prometheus
   RECREATE, do not SIGHUP: sed -i replaces the file's INODE and docker binds a
   file by inode, so the container keeps reading the original. Prometheus will
   log "Loading configuration file" and reload the OLD content, and
   `docker exec promtool check config` will validate that stale copy and report
   SUCCESS. Only a recreate re-resolves the path.

1. EventBridge schedules -- BOTH the target and the IAM policy ARN.
   The 2026-09-16 outage was an IAM Resource ARN that never expanded; it is
   region-scoped, so a region move changes it twice.
     aws scheduler update-schedule --name p5-stop  --region ap-northeast-1 ... \\
       --target '{"Input":"{\\"InstanceIds\\":[\\"$IID\\"]}", ...}'
     aws scheduler update-schedule --name p5-start --region ap-northeast-1 ... (same)
   IAM policy Resource must become:
     arn:aws:ec2:$REGION:<acct>:instance/$IID
   Verify, do not assume:
     aws iam simulate-principal-policy --policy-source-arn <role-arn> \\
       --action-names ec2:StopInstances ec2:StartInstances \\
       --resource-arns arn:aws:ec2:$REGION:<acct>:instance/$IID

2. ssh: p5.rs -> $IID, and ssm-ssh-proxy's region -> $REGION.
   SSM permissions are region-scoped (see the GLM box region trap).

3. The OLD us-west-1 instance: terminate it once this one serves, and delete
   its p5-start schedule. A capacity recovery there would bill a second p5.

4. Pricing: spot here is ~\$20.23/h vs the \$23.29 the comments and
   model_prices.json are derived from. Re-derive both, or spend records drift.
     input  = rate / (12,023 * 3600)
     output = rate / ( 2,567 * 3600)

5. Delete the source AMI + snapshot in us-west-1 once the new box is proven;
   a 200 GB snapshot is ~\$10/month to keep lying around.
CHECKLIST
