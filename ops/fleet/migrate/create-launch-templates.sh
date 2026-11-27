#!/usr/bin/env bash
# create-launch-templates.sh -- pre-stage a p5 worker launch in every peered region.
#
#     ./create-launch-templates.sh              # create or update, all regions
#     ./create-launch-templates.sh --dry-run    # show what it would do
#     REGIONS="ap-northeast-1" ./create-launch-templates.sh
#
# WHY. On 2026-09-21 us-west-1 ran out of p5 capacity and on 2026-09-22 AWS
# reclaimed the us-east-2 instance. Both times the recovery was a human
# improvising AMI lookups, subnet ids and security groups under time pressure --
# and the improvisation is where the mistakes live (a stale region in ssh config
# reads as "the instance is down"; an AZ NAME copied from a placement score that
# reported an AZ ID lands in the wrong AZ entirely). A launch template makes the
# next move `run-instances --launch-template`, with the decisions already made.
#
# WHAT IT DELIBERATELY LEAVES OUT: the subnet. That is chosen at launch from the
# placement score (ops/fleet/migrate/find-capacity.sh), because which AZ has
# capacity is the one thing that is different every time.
#
# ORDER OF PREFERENCE, once scores are in hand:
#   1. ap-northeast-1c -- the HUB'S OWN AZ. Same VPC, so no peering, no route,
#      no cross-region data transfer, sub-ms RTT instead of ~150 ms. Strictly
#      better than anywhere else when it has capacity.
#   2/3. us-east-2, us-west-1 -- peered, but every request pays the crossing and
#      the 172.31.0.0/16 route has to be REPLACED (never created: both default
#      VPCs use the same CIDR and one table cannot hold two routes for a prefix).
set -uo pipefail

# Only --dry-run or nothing. Anything else -- a typo like --dryrun included --
# must not fall through to a real run.
DRY=0
case "$#:${1:-}" in
  0:) ;;
  1:--dry-run) DRY=1 ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REGIONS=${REGIONS:-"ap-northeast-1 us-east-2 us-west-1"}
TYPE=${TYPE:-p5.48xlarge}
# glm-worker, not vd-dataplatform-transform: the hunter's policy may only
# iam:PassRole glm-worker, so a template naming any other profile makes every
# automated launch fail with AccessDenied. glm-worker also has the ECR pull the
# old role lacks. Create it first with ops/iam/create-fleet-iam.sh.
PROFILE=${PROFILE:-glm-worker}
# The glm-fleet value is NOT overridable here. The hunter's policy allows
# RunInstances only from templates whose glm-fleet tag equals the value it was
# rendered with, and this script overwrites that tag on existing templates -- so
# a local override would silently revoke the grant it is meant to satisfy. Read
# it from the rendered policy, which render-fleet-iam.py --check ties to
# variables.tf and terraform.tfvars.
python3 "$HERE/../../iam/render-fleet-iam.py" --check >/dev/null || {
  echo "ops/iam/fleet/ is stale -- run ops/iam/render-fleet-iam.py first" >&2; exit 1; }
FLEET_TAG=$(python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
st = next(s for s in doc["Statement"] if s.get("Sid") == "RunInstancesFromFleetTemplates")
print(st["Condition"]["StringEquals"]["ec2:ResourceTag/glm-fleet"])
' "$HERE/../../iam/fleet/glm-fleet-hunter-policy.json")
AMI_NAME=${AMI_NAME:-"Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 24.04) 20260828"}
HUB_IP=${HUB_IP:-10.0.27.167}        # hub private IP; SG source, /32
LT_NAME=${LT_NAME:-glm-p5-worker}
SG_NAME=${SG_NAME:-glm-worker}

run() { if [ "$DRY" = 1 ]; then echo "    would: $*"; else "$@"; fi; }
FAILED=0

# The profile must exist BEFORE a template names it. EC2 accepts a template
# version naming a missing profile with only a ValidationWarning (which the
# --query below would discard), and this script then makes that version the
# default -- so the next reclaim's run-instances would fail mid-outage with
# "Invalid IAM Instance Profile name". IAM is global: check once.
if ! aws iam get-instance-profile --instance-profile-name "$PROFILE" >/dev/null 2>&1; then
  if [ "$DRY" = 1 ]; then
    echo "WARNING: instance profile '$PROFILE' not found (or not readable); a real run would stop here"
  else
    echo "instance profile '$PROFILE' does not exist -- run ops/iam/create-fleet-iam.sh first" >&2
    exit 1
  fi
fi

for R in $REGIONS; do
  echo "=== $R ==="

  AMI=$(aws ec2 describe-images --region "$R" --owners amazon \
          --filters "Name=name,Values=$AMI_NAME" \
          --query 'Images[0].ImageId' --output text 2>/dev/null)
  if [ -z "$AMI" ] || [ "$AMI" = "None" ]; then
    echo "  SKIP: '$AMI_NAME' not found here (same name, different id per region --"
    echo "        never copy an AMI id across regions)"
    continue
  fi
  echo "  ami      $AMI"

  # The VPC that already peers to the hub, else the default VPC. us-east-2 and
  # us-west-1 workers live in the default VPC (172.31.0.0/16); ap-northeast-1
  # uses the hub's own VPC, which is the whole point of preferring it.
  VPC=$(aws ec2 describe-vpcs --region "$R" \
          --filters Name=isDefault,Values=true \
          --query 'Vpcs[0].VpcId' --output text 2>/dev/null)
  [ "$R" = "ap-northeast-1" ] && VPC=${HUB_VPC:-vpc-0a1c81c1592795382}
  if [ -z "$VPC" ] || [ "$VPC" = "None" ]; then
    echo "  SKIP: no usable VPC"; continue
  fi
  echo "  vpc      $VPC"

  # Security group: 8001 from the hub ONLY. Reused if it already exists, because
  # this script must be safe to re-run.
  SG=$(aws ec2 describe-security-groups --region "$R" \
         --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=$VPC" \
         --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)
  if [ -z "$SG" ] || [ "$SG" = "None" ]; then
    echo "  sg       creating $SG_NAME"
    SG=$(run aws ec2 create-security-group --region "$R" --group-name "$SG_NAME" \
           --description "p5 worker: 8001 from the hub only, no SSH" \
           --vpc-id "$VPC" --query GroupId --output text)
    [ "$DRY" = 1 ] && SG="sg-DRYRUN"
    run aws ec2 authorize-security-group-ingress --region "$R" --group-id "$SG" \
        --protocol tcp --port 8001 --cidr "$HUB_IP/32"
    run aws ec2 create-tags --region "$R" --resources "$SG" \
        --tags Key=Name,Value="$SG_NAME" Key=Owner,Value=reserved
  else
    echo "  sg       $SG (exists)"
  fi

  # NO SSH RULE, EVER. Admin access is SSM, which needs only egress. An inbound
  # 22 here would be the one hole in a posture the rest of the stack maintains.
  DATA=$(cat <<JSON
{
  "ImageId": "$AMI",
  "InstanceType": "$TYPE",
  "IamInstanceProfile": {"Name": "$PROFILE"},
  "SecurityGroupIds": ["$SG"],
  "BlockDeviceMappings": [
    {"DeviceName": "/dev/sda1",
     "Ebs": {"VolumeSize": 200, "VolumeType": "gp3", "DeleteOnTermination": true}}
  ],
  "InstanceMarketOptions": {
    "MarketType": "spot",
    "SpotOptions": {"SpotInstanceType": "persistent",
                    "InstanceInterruptionBehavior": "stop"}
  },
  "TagSpecifications": [
    {"ResourceType": "instance",
     "Tags": [{"Key": "Name", "Value": "p5-worker"},
              {"Key": "Owner", "Value": "reserved"},
              {"Key": "glm-role", "Value": "worker"},
              {"Key": "glm-profile", "Value": "hopper-deepseek-v41-tp8"},
              {"Key": "glm-artifacts-bucket", "Value": "vd-glm-artifacts"}]},
    {"ResourceType": "spot-instances-request",
     "Tags": [{"Key": "Owner", "Value": "reserved"},
              {"Key": "glm-role", "Value": "worker"}]},
    {"ResourceType": "volume",
     "Tags": [{"Key": "Owner", "Value": "reserved"},
              {"Key": "glm-role", "Value": "worker"}]}
  ],
  "MetadataOptions": {"HttpTokens": "required", "InstanceMetadataTags": "enabled"}
}
JSON
)
  # TAGS. glm-role=worker goes on the instance AND the spot request: the hunter's
  # policy requires it on both at RunInstances time. glm-fleet goes on the
  # TEMPLATE only, never on what it launches. glm-fleet on an instance is what
  # puts it in the hunter's inventory, and the hunter's hygiene assumes
  # bootstrap.sh ran: a hand-provisioned worker never gets glm-state=ready, so it
  # would be stopped 40 min after every start and terminated after any stop
  # longer than 6 h (found in review, 2026-09-23).
  #
  # persistent + stop is not a detail: it is why the 2026-09-22 reclaim kept the
  # same instance id AND private IP, so the hub needed no change at all when
  # capacity came back. A one-time request terminates instead, and that costs a
  # full re-provision plus an IP update in three files.

  LT_ID=$(aws ec2 describe-launch-templates --region "$R" \
            --launch-template-names "$LT_NAME" \
            --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null) || LT_ID=""
  [ "$LT_ID" = "None" ] && LT_ID=""
  if [ -n "$LT_ID" ]; then
    echo "  lt       $LT_NAME ($LT_ID) exists -- adding a version"
    if [ "$DRY" = 1 ]; then
      run aws ec2 create-launch-template-version --region "$R" --launch-template-id "$LT_ID" \
        --source-version '$Latest' --launch-template-data "<the JSON above>"
      run aws ec2 modify-launch-template --region "$R" --launch-template-id "$LT_ID" --default-version "<new version>"
      run aws ec2 create-tags --region "$R" --resources "$LT_ID" --tags Key=Owner,Value=reserved Key=glm-fleet,Value="$FLEET_TAG"
      continue
    fi
    # Every step below depends on the one before it. The old version of this
    # block ran all three regardless (no set -e), so a failed version create
    # still re-pinned $Latest -- the OLD version -- and exited 0: the operator
    # believed the fixes were live while launches kept using the old config.
    # The default is set to the version just created, by number, never $Latest.
    if ! VER=$(aws ec2 create-launch-template-version --region "$R" --launch-template-id "$LT_ID" \
                 --source-version '$Latest' --launch-template-data "$DATA" \
                 --query 'LaunchTemplateVersion.VersionNumber' --output text) \
       || ! [[ "$VER" =~ ^[0-9]+$ ]]; then
      echo "  FAILED   create-launch-template-version in $R -- default left unchanged" >&2
      FAILED=$((FAILED + 1)); continue
    fi
    if ! aws ec2 modify-launch-template --region "$R" --launch-template-id "$LT_ID" \
           --default-version "$VER" >/dev/null; then
      echo "  FAILED   version $VER created in $R but NOT made default" >&2
      FAILED=$((FAILED + 1)); continue
    fi
    echo "  lt       version $VER is now the default"
    # The hunter may only RunInstances from a template tagged glm-fleet. The tag
    # lives on the template resource, so versions do not carry it; a template
    # created before 2026-09-23 needs it added.
    if ! aws ec2 create-tags --region "$R" --resources "$LT_ID" \
           --tags Key=Owner,Value=reserved Key=glm-fleet,Value="$FLEET_TAG"; then
      echo "  FAILED   could not tag $LT_ID glm-fleet=$FLEET_TAG in $R" >&2
      FAILED=$((FAILED + 1)); continue
    fi
  else
    echo "  lt       creating $LT_NAME"
    if [ "$DRY" = 1 ]; then
      run aws ec2 create-launch-template --region "$R" --launch-template-name "$LT_NAME" \
        --launch-template-data "<the JSON above>" \
        --tag-specifications "ResourceType=launch-template,Tags=[{Key=Owner,Value=reserved},{Key=glm-fleet,Value=$FLEET_TAG}]"
      continue
    fi
    if ! aws ec2 create-launch-template --region "$R" \
           --launch-template-name "$LT_NAME" \
           --launch-template-data "$DATA" \
           --tag-specifications "ResourceType=launch-template,Tags=[{Key=Owner,Value=reserved},{Key=glm-fleet,Value=$FLEET_TAG}]" \
           --query 'LaunchTemplate.LaunchTemplateId' --output text; then
      echo "  FAILED   create-launch-template in $R" >&2
      FAILED=$((FAILED + 1)); continue
    fi
  fi
done

cat <<'NOTE'

=== launching from one of these ===
  # 1. where is there capacity? (ONE call -- the API is capped at 10
  #    configurations per 24 h, and the region list is not what costs you one)
  ops/fleet/migrate/find-capacity.sh

  # 2. map the winning AZ *ID* to an AZ *NAME* in THIS account -- they differ per
  #    account, and launching by name off a score lands you in the wrong AZ
  aws ec2 describe-availability-zones --region <R> \
    --query 'AvailabilityZones[].{Name:ZoneName,Id:ZoneId}' --output table

  # 3. launch; subnet is the only thing the template leaves open
  aws ec2 run-instances --region <R> \
    --launch-template LaunchTemplateName=glm-p5-worker \
    --subnet-id <public subnet in that AZ> \
    --associate-public-ip-address \
    --query 'Instances[].[InstanceId,PrivateIpAddress]' --output text

  # --associate-public-ip-address IS REQUIRED. The checkpoint is a 476 GB
  # HuggingFace pull on every boot where the instance store was wiped. Through an
  # IGW that is free; through a NAT gateway it is ~$30 a boot, ~$885/month at one
  # boot a day. Verify the subnet actually routes 0.0.0.0/0 to an igw-.

  # 4. then provision and cut over
  rsync -a --delete ops/ <box>:/tmp/repo-ops/
  ssh <box> 'sudo bash /tmp/repo-ops/fleet/migrate/provision-worker.sh'
  ops/fleet/migrate/cutover-worker.sh      # api_base AND the Prometheus target
NOTE

if [ "$FAILED" -ne 0 ]; then
  echo "$FAILED region step(s) FAILED -- see above. Do not assume the fixes are live there." >&2
  exit 1
fi
