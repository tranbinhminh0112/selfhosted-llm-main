#!/usr/bin/env bash
# swap-hub-profile.sh -- move the hub onto glm-fleet-hunter, with a rollback that works.
#
#     ./ops/iam/swap-hub-profile.sh              # preflight only: is it safe, and what would change
#     ./ops/iam/swap-hub-profile.sh --apply      # swap, then verify
#     ./ops/iam/swap-hub-profile.sh --rollback   # restore the profile recorded by --apply
#
# WHY A SCRIPT. The team's tunnel is an SSM session to the hub, so a wrong swap
# locks everyone out. The earlier runbook existed in three diverging copies, and
# the one printed by create-fleet-iam.sh said to roll back "with the same
# command" -- the pre-swap association id. The swap retires that id and returns a
# new one, so that rollback failed at exactly the moment it was needed. Here the
# rollback looks up the CURRENT association and restores the recorded profile
# ARN (not a role name, which is not what the API takes).
#
# Run from a laptop with EC2 + IAM + SSM read rights. Every AWS call here is an
# EC2/IAM/SSM API call, so --rollback still works if SSM to the hub is broken.
#
# WHAT IT REFUSES. --apply stops if the new profile is empty or lacks
# AmazonSSMManagedInstanceCore (instant lockout), or if the current role carries
# grants the new role does not (the hub loses them the moment the swap lands).
# The second check can be overridden with FORCE=1 once you have mirrored them --
# as separate managed policies, never inside glm-fleet-hunter's inline policy,
# which create-fleet-iam.sh and Terraform both overwrite.
set -euo pipefail

usage() { echo "usage: $0 [--apply | --rollback]" >&2; exit 2; }
mode=preflight
case "$#:${1:-}" in
  0:) ;;
  1:--apply) mode=apply ;;
  1:--rollback) mode=rollback ;;
  *) usage ;;
esac

HUB_INSTANCE=${HUB_INSTANCE:-i-0e3e65d6d93b01d6a}
HUB_REGION=${HUB_REGION:-ap-northeast-1}
HUB_SSH=${HUB_SSH:-llm.rs}                 # ssh alias that opens an SSM session to the hub
NEW_PROFILE=${NEW_PROFILE:-glm-fleet-hunter}
STATE=${STATE:-$HOME/.glm-hub-profile-rollback}
VERIFY_TIMEOUT=${VERIFY_TIMEOUT:-300}
BASELINE="AmazonSSMManagedInstanceCore CloudWatchAgentServerPolicy"

say()  { echo "swap-hub: $*"; }
fail() { echo "swap-hub: REFUSING -- $*" >&2; exit 1; }

current_association() {  # -> "<assoc-id> <profile-arn>" of the LIVE association
  aws ec2 describe-iam-instance-profile-associations --region "$HUB_REGION" \
    --filters "Name=instance-id,Values=$HUB_INSTANCE" "Name=state,Values=associated" \
    --query 'IamInstanceProfileAssociations[0].[AssociationId,IamInstanceProfile.Arn]' --output text
}
profile_name_of() { printf '%s\n' "${1##*/}"; }          # ARN may carry a path
role_of_profile() {
  aws iam get-instance-profile --instance-profile-name "$1" \
    --query 'InstanceProfile.Roles[].RoleName' --output text 2>/dev/null || true
}
attached_names() {
  aws iam list-attached-role-policies --role-name "$1" \
    --query 'AttachedPolicies[].PolicyName' --output text 2>/dev/null || true
}
inline_names() {
  aws iam list-role-policies --role-name "$1" --query 'PolicyNames' --output text 2>/dev/null || true
}

verify() {  # -> 0 when the hub is on $NEW_PROFILE AND reachable over SSM
  local deadline=$(( $(date +%s) + VERIFY_TIMEOUT )) ping arn
  while [ "$(date +%s)" -lt "$deadline" ]; do
    ping=$(aws ssm describe-instance-information --region "$HUB_REGION" \
             --filters "Key=InstanceIds,Values=$HUB_INSTANCE" \
             --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
    # A NEW session every attempt: the one you are typing in proves nothing.
    arn=$(ssh -o BatchMode=yes -o ConnectTimeout=40 "$HUB_SSH" \
            'aws sts get-caller-identity --query Arn --output text' 2>/dev/null || true)
    say "  ssm ping=${ping:-?}  box identity=${arn:-<no session>}"
    case "$arn" in
      *":assumed-role/$1/"*) [ "$ping" = "Online" ] && return 0 ;;
    esac
    sleep 15
  done
  return 1
}

# ---------------------------------------------------------------- rollback
if [ "$mode" = rollback ]; then
  [ -f "$STATE" ] || fail "no rollback state at $STATE (was --apply run from this machine?)"
  old_arn=$(sed -n 's/^old_profile_arn=//p' "$STATE")
  [ -n "$old_arn" ] || fail "$STATE has no old_profile_arn"
  read -r assoc cur_arn <<<"$(current_association)"
  [ -n "$assoc" ] && [ "$assoc" != "None" ] || fail "hub $HUB_INSTANCE has no live association"
  say "live association $assoc ($cur_arn) -> restoring $old_arn"
  aws ec2 replace-iam-instance-profile-association --region "$HUB_REGION" \
    --association-id "$assoc" --iam-instance-profile "Arn=$old_arn" \
    --query 'IamInstanceProfileAssociation.AssociationId' --output text
  old_role=$(role_of_profile "$(profile_name_of "$old_arn")")
  if verify "$old_role"; then say "rolled back and verified"; else say "rolled back; verification did not confirm within ${VERIFY_TIMEOUT}s -- check SSM by hand"; fi
  exit 0
fi

# ---------------------------------------------------------------- preflight
read -r assoc cur_arn <<<"$(current_association)"
[ -n "$assoc" ] && [ "$assoc" != "None" ] || fail "hub $HUB_INSTANCE has no live instance profile association"
cur_profile=$(profile_name_of "$cur_arn")
cur_role=$(role_of_profile "$cur_profile")
say "hub $HUB_INSTANCE: association $assoc, profile $cur_profile, role ${cur_role:-<none>}"

if [ "$cur_profile" = "$NEW_PROFILE" ]; then
  say "already on $NEW_PROFILE -- nothing to do"
  exit 0
fi

new_role=$(role_of_profile "$NEW_PROFILE")
[ -n "$new_role" ] || fail "instance profile $NEW_PROFILE is missing or EMPTY -- the hub would have no credentials. Run ops/iam/create-fleet-iam.sh."
new_attached=$(attached_names "$new_role")
case " $new_attached " in
  *" AmazonSSMManagedInstanceCore "*) say "new role $new_role has AmazonSSMManagedInstanceCore" ;;
  *) fail "$new_role lacks AmazonSSMManagedInstanceCore -- the team's tunnel would die with the swap" ;;
esac

missing=""
for p in $(attached_names "$cur_role"); do
  case " $BASELINE $new_attached " in *" $p "*) ;; *) missing="$missing $p" ;; esac
done
inline=$(inline_names "$cur_role")
[ -n "$missing" ] && say "current role $cur_role has managed policies $NEW_PROFILE does NOT:$missing"
[ -n "$inline" ]  && say "current role $cur_role has INLINE policies (not comparable by name): $inline"
if [ -n "$missing$inline" ]; then
  say "the hub loses these the moment the swap lands. Mirror what it needs onto $new_role"
  say "as SEPARATE customer-managed policies, then re-run. FORCE=1 overrides this check."
  unsafe=1
else
  say "no grants would be lost"
  unsafe=0
fi

if [ "$mode" = preflight ]; then
  say "preflight only. --apply would replace $assoc with $NEW_PROFILE and record $cur_arn for --rollback."
  exit 0
fi

# ---------------------------------------------------------------- apply
[ "$unsafe" = 0 ] || [ "${FORCE:-0}" = 1 ] || fail "grants would be lost (see above); FORCE=1 to proceed anyway"

# Record the way back BEFORE changing anything.
umask 077
printf 'instance=%s\nregion=%s\nold_profile_arn=%s\nswapped_at=%s\n' \
  "$HUB_INSTANCE" "$HUB_REGION" "$cur_arn" "$(date -u +%FT%TZ)" > "$STATE"
say "rollback state written to $STATE"

new_assoc=$(aws ec2 replace-iam-instance-profile-association --region "$HUB_REGION" \
              --association-id "$assoc" --iam-instance-profile "Name=$NEW_PROFILE" \
              --query 'IamInstanceProfileAssociation.AssociationId' --output text)
say "swapped: $assoc retired, live association is now $new_assoc"

if verify "$new_role"; then
  say "verified: box identity is $new_role and SSM is Online."
  say "The SSM agent re-reads credentials when its cached ones expire, so keep $STATE"
  say "until a session opened an hour from now also succeeds."
else
  echo >&2
  echo "swap-hub: NOT VERIFIED within ${VERIFY_TIMEOUT}s. If sessions are failing, roll back now:" >&2
  echo "          $0 --rollback" >&2
  exit 1
fi
