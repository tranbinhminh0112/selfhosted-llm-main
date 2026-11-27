#!/usr/bin/env bash
# create-fleet-iam.sh -- create the two fleet roles by hand, exactly as
# ops/fleet/terraform/iam.tf would, so Terraform can adopt them later.
#
#     ./ops/iam/create-fleet-iam.sh --dry-run   # print the calls only
#     ./ops/iam/create-fleet-iam.sh             # create, or converge what exists
#
# Run with credentials that can manage IAM. It does NOT touch the hub's instance
# profile. Swapping that is the one step that can cut the whole team off (their
# tunnel is an SSM session to the hub), so it has its own script with its own
# preflight and rollback: ops/iam/swap-hub-profile.sh.
#
# Policy JSON comes from ops/iam/fleet/, rendered from the same templates
# Terraform reads. The script refuses to run if that render is stale.
#
# CONVERGES, NOT JUST CREATES. Re-running brings an existing role back to what
# iam.tf declares: description, trust policy, tags, inline policy, managed
# attachments, and the role's membership in its instance profile. That matters
# because the other path -- creating a role in the console first -- leaves a
# different description and no tags, and the post-import `terraform plan` would
# then show a diff that means nothing.
#
# OWNERSHIP OF THE INLINE POLICY. This script and Terraform BOTH own each role's
# inline policy (named after the role) and both overwrite it. Anything added to
# it by hand is lost on the next run of either. If the hub needs grants beyond
# this policy -- e.g. something vd-dataplatform-transform gives it today --
# attach them as SEPARATE customer-managed policies, never inside the inline one.
set -euo pipefail

usage() { echo "usage: $0 [--dry-run]" >&2; exit 2; }
DRY=0
case "$#:${1:-}" in
  0:) ;;
  1:--dry-run) DRY=1 ;;
  *) usage ;;   # a typo like --dryrun must not become a real run
esac

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DOCS="$HERE/fleet"

python3 "$HERE/render-fleet-iam.py" --check

# The glm-fleet tag value, from the rendered hunter policy -- the one source
# --check ties to variables.tf and terraform.tfvars. Hard-coding it here is how
# the role tags and the policy's condition would drift apart.
FLEET_TAG=$(python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
st = next(s for s in doc["Statement"] if s.get("Sid") == "RunInstancesFromFleetTemplates")
print(st["Condition"]["StringEquals"]["ec2:ResourceTag/glm-fleet"])
' "$DOCS/glm-fleet-hunter-policy.json")

run() { if [ "$DRY" = 1 ]; then printf '  would:'; printf ' %q' "$@"; echo; else "$@"; fi; }
exists_role()    { aws iam get-role --role-name "$1" >/dev/null 2>&1; }
exists_profile() { aws iam get-instance-profile --instance-profile-name "$1" >/dev/null 2>&1; }
profile_roles()  { aws iam get-instance-profile --instance-profile-name "$1" \
                     --query 'InstanceProfile.Roles[].RoleName' --output text 2>/dev/null || true; }

make_role() {  # name description glm-role policy-file managed-arns...
  local name=$1 desc=$2 grole=$3 policy=$4; shift 4
  local tags=("Key=Owner,Value=reserved" "Key=glm-fleet,Value=$FLEET_TAG" "Key=glm-role,Value=$grole")
  echo "=== $name ==="
  if exists_role "$name"; then
    echo "  role exists -- converging description, trust policy and tags to iam.tf"
    run aws iam update-role --role-name "$name" --description "$desc"
    run aws iam update-assume-role-policy --role-name "$name" \
      --policy-document "file://$DOCS/ec2-trust.json"
    run aws iam tag-role --role-name "$name" --tags "${tags[@]}"
  else
    run aws iam create-role --role-name "$name" --description "$desc" \
      --assume-role-policy-document "file://$DOCS/ec2-trust.json" --tags "${tags[@]}"
  fi
  run aws iam put-role-policy --role-name "$name" --policy-name "$name" \
    --policy-document "file://$DOCS/$policy"
  for arn in "$@"; do
    run aws iam attach-role-policy --role-name "$name" --policy-arn "$arn"
  done

  if exists_profile "$name"; then
    run aws iam tag-instance-profile --instance-profile-name "$name" \
      --tags Key=Owner,Value=reserved "Key=glm-fleet,Value=$FLEET_TAG"
  else
    run aws iam create-instance-profile --instance-profile-name "$name" \
      --tags Key=Owner,Value=reserved "Key=glm-fleet,Value=$FLEET_TAG"
  fi

  # The role must be INSIDE the profile, checked every run rather than assumed.
  # create-instance-profile and add-role-to-instance-profile are two calls; a run
  # that dies between them (Ctrl-C, expired session, missing iam:PassRole) leaves
  # an empty profile, which the old version of this script then reported as
  # fine forever. EC2 rejects an empty profile at launch, and on the hub it
  # would mean no credentials at all.
  local roles
  roles=$(profile_roles "$name")
  case " $roles " in
    *" $name "*) echo "  profile contains $name" ;;
    "  ")        run aws iam add-role-to-instance-profile --instance-profile-name "$name" --role-name "$name" ;;
    *)
      echo "  ERROR: instance profile $name holds role(s) '$roles', not $name." >&2
      echo "         A profile holds one role; remove the wrong one by hand and re-run." >&2
      exit 1 ;;
  esac
}

# Worker FIRST: the hunter's policy grants iam:PassRole on the worker role's
# ARN, and every hunter launch passes it. Without glm-worker, LAUNCH fails
# closed with AccessDenied on PassRole -- correct, but not useful.
make_role glm-worker \
  "Spot LLM worker: S3 artefacts read, ECR pull, tag self, SSM" worker \
  glm-worker-policy.json \
  arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore

make_role glm-fleet-hunter \
  "LLM hub: launch/stop/terminate spot workers (tag-scoped); SSM + CloudWatch" hunter \
  glm-fleet-hunter-policy.json \
  arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore \
  arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy

cat <<'NOTE'

=== verify the tag scoping before trusting it ===
  # expect: allowed
  aws iam simulate-principal-policy \
    --policy-source-arn arn:aws:iam::732453274469:role/glm-fleet-hunter \
    --action-names ec2:StopInstances \
    --resource-arns arn:aws:ec2:us-east-2:732453274469:instance/i-0243e2350f50a670a \
    --context-entries ContextKeyName=ec2:ResourceTag/glm-role,ContextKeyValues=worker,ContextKeyType=string \
    --query 'EvaluationResults[].EvalDecision' --output text
  # expect: implicitDeny -- same call against anything that is not a worker (the hub)
  aws iam simulate-principal-policy \
    --policy-source-arn arn:aws:iam::732453274469:role/glm-fleet-hunter \
    --action-names ec2:StopInstances \
    --resource-arns arn:aws:ec2:ap-northeast-1:732453274469:instance/i-0e3e65d6d93b01d6a \
    --context-entries ContextKeyName=ec2:ResourceTag/glm-role,ContextKeyValues=hub,ContextKeyType=string \
    --query 'EvaluationResults[].EvalDecision' --output text

=== next ===
  Hub instance profile: ops/iam/swap-hub-profile.sh   (preflight only, no flags)
  Terraform adoption:   set adopt_hand_made_iam = true in terraform.tfvars, then
                        read the IMPORTING plan -- it must list only "will be
                        imported" for IAM. A "~ update in-place" there means a
                        role differs from iam.tf; the plan AFTER the apply is
                        clean by construction and cannot tell you that.
NOTE
