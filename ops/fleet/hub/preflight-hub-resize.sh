#!/usr/bin/env bash
# preflight-hub-resize.sh -- READ-ONLY checks before turning the GPU box into the
# lightweight hub by changing its instance type in place (g7e.24xlarge ->
# m7i.2xlarge, SAME instance id so every IAM/script reference stays valid).
#
# Changes nothing. Run from a checkout on the laptop:
#   ops/fleet/hub/preflight-hub-resize.sh            # target m7i.2xlarge
#   TARGET=m7i.4xlarge ops/fleet/hub/preflight-hub-resize.sh
#
# The EC2 API calls need a profile with ec2:Describe* (the box's own role
# vd-dataplatform-transform has none), so they run here; the host checks run
# over ssh llm.rs. Each check prints OK / WARN / BLOCK and a one-line reason.
set -uo pipefail
PROFILE=${PROFILE:-rs}; REGION=${REGION:-ap-northeast-1}
INSTANCE=${INSTANCE:-i-0e3e65d6d93b01d6a}; HOST=${HOST:-llm.rs}
TARGET=${TARGET:-m7i.2xlarge}
AWS="aws --profile $PROFILE --region $REGION"
rc=0
ok()    { printf '  \033[32mOK\033[0m    %s\n' "$*"; }
warn()  { printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
block() { printf '  \033[31mBLOCK\033[0m %s\n' "$*"; rc=1; }
hdr()   { printf '\n== %s\n' "$*"; }

hdr "instance $INSTANCE -> $TARGET"
J=$($AWS ec2 describe-instances --instance-ids "$INSTANCE" \
      --query 'Reservations[0].Instances[0]' --output json) || { echo "describe-instances failed"; exit 2; }
py() { python3 -c "import json,sys;d=json.load(sys.stdin);$1" <<<"$J"; }
CUR=$(py 'print(d["InstanceType"])'); AZ=$(py 'print(d["Placement"]["AvailabilityZone"])')
LIFE=$(py 'print(d.get("InstanceLifecycle","on-demand"))'); TEN=$(py 'print(d["Placement"]["Tenancy"])')
echo "  current=$CUR az=$AZ lifecycle=$LIFE tenancy=$TEN state=$(py 'print(d["State"]["Name"])')"
[ "$LIFE" = spot ] && block "spot instances cannot change instance type -- this must be on-demand" \
                   || ok "on-demand: modify-instance-attribute is allowed"
[ "$TEN" = default ] && ok "default tenancy" || warn "tenancy=$TEN may restrict the target family"

# 1. Is the target even offered in THIS AZ? A stop/start lands in the same AZ.
hdr "target availability in $AZ"
if $AWS ec2 describe-instance-type-offerings --location-type availability-zone \
     --filters Name=instance-type,Values="$TARGET" Name=location,Values="$AZ" \
     --query 'InstanceTypeOfferings[0].InstanceType' --output text 2>/dev/null | grep -q "$TARGET"; then
  ok "$TARGET is offered in $AZ"
else
  block "$TARGET is NOT offered in $AZ -- the start will fail after you have already stopped"
fi

# 2. EFA: g7e may carry an EFA interface. m7i does not support EFA, and an
#    attached EFA ENI makes the modify (or the subsequent start) fail.
hdr "network interfaces"
EFA=$(py 'print(sum(1 for n in d["NetworkInterfaces"] if n.get("InterfaceType") in ("efa","efa-only")))')
[ "$EFA" = 0 ] && ok "no EFA interface attached" \
               || block "$EFA EFA interface(s) attached -- detach before the type change (m7i has no EFA)"

# 3. Public IP: auto-assigned addresses are RELEASED on stop. An EIP survives.
hdr "public address"
PUB=$(py 'print(d.get("PublicIpAddress","-"))')
if $AWS ec2 describe-addresses --filters Name=instance-id,Values="$INSTANCE" \
     --query 'Addresses[0].AllocationId' --output text 2>/dev/null | grep -q '^eipalloc'; then
  ok "Elastic IP $PUB -- survives the stop/start"
else
  warn "public IP $PUB is auto-assigned and WILL CHANGE on stop/start (SSM does not care; check nothing else pins it)"
fi

# 4. The target's RAM vs what the obs stack actually needs.
hdr "target sizing"
$AWS ec2 describe-instance-types --instance-types "$TARGET" \
  --query 'InstanceTypes[0].[VCpuInfo.DefaultVCpus,MemoryInfo.SizeInMiB,InstanceStorageSupported,NetworkInfo.NetworkPerformance]' \
  --output text | awk '{printf "  vcpu=%s ram=%.0fGiB instance_store=%s net=%s %s %s\n",$1,$2/1024,$3,$4,$5,$6}'

# ---------------------------------------------------------------- host checks
hdr "host checks over $HOST"
ssh -o BatchMode=yes "$HOST" 'bash -s' <<'REMOTE' || echo "  (ssh failed -- run these by hand)"
o(){ printf '  \033[32mOK\033[0m    %s\n' "$*"; }; w(){ printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
b(){ printf '  \033[31mBLOCK\033[0m %s\n' "$*"; }

# A. docker default-runtime: DLAMIs often set nvidia. On a GPU-less host that
#    makes EVERY container fail to start -- LiteLLM, Postgres, Grafana, all of it.
if [ -f /etc/docker/daemon.json ] && grep -q '"default-runtime"[[:space:]]*:[[:space:]]*"nvidia"' /etc/docker/daemon.json; then
  b 'daemon.json sets default-runtime=nvidia -- remove it BEFORE the stop or the whole stack fails to start'
else
  o 'docker default-runtime is not nvidia'
fi

# B. fstab entries for the instance store. m7i.2xlarge has NO instance store;
#    a non-nofail fstab line for it can hang the boot.
if grep -qs '/opt/dlami/nvme' /etc/fstab && ! grep -s '/opt/dlami/nvme' /etc/fstab | grep -q nofail; then
  b '/etc/fstab mounts /opt/dlami/nvme without nofail -- m7i has no instance store, boot may hang'
else
  o 'no blocking fstab entry for /opt/dlami/nvme'
fi

# C. GPU units that must be disabled before the stop (they crash-loop on m7i).
for u in vllm-glm-nvfp4.service vllm-glm.service model-nvme-sync-nvfp4.service model-nvme-sync.service; do
  s=$(systemctl is-enabled "$u" 2>/dev/null || echo absent)
  case "$s" in enabled) b "$u is ENABLED -- systemctl disable it before the stop";; absent) o "$u absent";; *) o "$u $s";; esac
done

# D. Containers started with --gpus (mooncake master) that would restart-loop.
g=$(docker ps -a --format '{{.Names}} {{.Status}}' 2>/dev/null | grep -i mooncake || true)
[ -n "$g" ] && w "mooncake container present: $g  (stop + rm, or it restart-loops with no GPU)" || o 'no mooncake container'

# E. The irreplaceable artefact: glm53:sm120-v5 is a LOCALLY built image
#    (8 SM120 patches) that exists nowhere else. EBS survives the resize, but
#    push it to ECR before you touch anything.
for i in glm53:sm120-v5 glm53:hopper-v028; do
  docker image inspect "$i" >/dev/null 2>&1 && w "$i present locally -- push to ECR first (exists nowhere else)" || o "$i not on this host"
done

# F. Checkpoints on the EBS root (these survive; the NVMe copies do not).
for p in /home/ubuntu/glm-5-3-flash-nvfp4 /home/ubuntu/glm-5-3-flash; do
  [ -d "$p" ] && w "$(du -sh "$p" 2>/dev/null | cut -f1) at $p -- EBS, survives the resize, but S3 it before decommissioning" || o "$p absent"
done
echo "  root fs: $(df -h / | awk 'NR==2{print $3" used / "$2" ("$5")"}')"

# G. What the obs stack is actually using right now, to size the target.
echo "  obs stack RSS now:"
docker stats --no-stream --format '    {{.Name}} {{.MemUsage}}' 2>/dev/null \
  | grep -E 'clickhouse|langfuse|litellm|prometheus|grafana|redis|minio|_db' || echo '    (docker stats unavailable)'
REMOTE

hdr "verdict"
[ $rc = 0 ] && echo "  no BLOCK -- read the WARNs, then stop / modify-instance-attribute / start" \
            || echo "  BLOCKers above must be cleared first"
exit $rc
