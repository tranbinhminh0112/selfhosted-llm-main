#!/usr/bin/env bash
# audit-ecr-private.sh -- READ-ONLY. Prove every ECR repository in the account is
# private and reachable only by this account.
#
#   ops/fleet/hub/audit-ecr-private.sh              # every region that has repos
#   REGIONS="us-west-1 ap-northeast-1" ops/fleet/hub/audit-ecr-private.sh
#
# "Private" is not one property. A repo in ECR *Private* is closed by default, but
# three separate things can open it, and only the first is obvious:
#   1. ECR PUBLIC  -- a different service (aws ecr-public, us-east-1 only). Anything
#      there is on gallery.ecr.aws, world-readable, no credentials needed.
#   2. a REPOSITORY policy with Principal "*"  -- anonymous pull on one repo.
#   3. a REGISTRY policy  -- cross-account access to every repo at once.
# This checks all three. Needs a profile with ecr:Describe*/GetRepositoryPolicy;
# the EC2 box roles do not have it, so run it from the laptop with --profile rs.
set -uo pipefail
PROFILE=${PROFILE:-rs}
AWS="aws --profile $PROFILE"
rc=0
ok()   { printf '  \033[32mOK\033[0m    %s\n' "$*"; }
bad()  { printf '  \033[31mPUBLIC\033[0m %s\n' "$*"; rc=1; }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$*"; }

echo "== 1. ECR PUBLIC registry (gallery.ecr.aws) =="
pub=$($AWS --region us-east-1 ecr-public describe-repositories \
        --query 'repositories[].repositoryName' --output text 2>/dev/null)
if [ -z "$pub" ] || [ "$pub" = "None" ]; then
  ok "no ECR Public repositories in this account"
else
  for r in $pub; do bad "ECR PUBLIC repository: $r  (world-readable on gallery.ecr.aws)"; done
fi

echo "== 2. registry-level policy (grants across ALL private repos) =="
for region in ${REGIONS:-$($AWS ec2 describe-regions --query 'Regions[].RegionName' --output text 2>/dev/null)}; do
  pol=$($AWS --region "$region" ecr get-registry-policy --query 'policyText' --output text 2>/dev/null)
  [ -z "$pol" ] || [ "$pol" = "None" ] && continue
  echo "$pol" | python3 -c '
import json,sys
d=json.load(sys.stdin)
for s in d.get("Statement",[]):
    p=s.get("Principal")
    flat=[p] if isinstance(p,str) else (list(p.values()) if isinstance(p,dict) else [])
    vals=[v for x in flat for v in (x if isinstance(x,list) else [x])]
    if s.get("Effect")=="Allow" and "*" in vals: print("WILDCARD")
    elif s.get("Effect")=="Allow": print("CROSSACCT "+",".join(map(str,vals)))
' | while read -r kind rest; do
      [ "$kind" = WILDCARD ] && bad "$region registry policy allows Principal * (every repo)" \
                             || warn "$region registry policy grants: $rest"
    done
done
[ -n "${REGIONS:-}" ] || echo "  (checked every enabled region)"

echo "== 3. private repositories and their policies =="
found=0
for region in ${REGIONS:-$($AWS ec2 describe-regions --query 'Regions[].RegionName' --output text 2>/dev/null)}; do
  repos=$($AWS --region "$region" ecr describe-repositories \
            --query 'repositories[].[repositoryName,imageTagMutability]' --output text 2>/dev/null)
  [ -z "$repos" ] && continue
  echo "  --- $region ---"
  while read -r name mut; do
    [ -z "$name" ] && continue
    found=$((found+1))
    pol=$($AWS --region "$region" ecr get-repository-policy --repository-name "$name" \
            --query 'policyText' --output text 2>/dev/null)
    if [ -z "$pol" ] || [ "$pol" = "None" ]; then
      verdict="no repository policy (account-only)"
      ok "$name  [$mut]  $verdict"
    else
      res=$(echo "$pol" | python3 -c '
import json,sys
d=json.load(sys.stdin); worst="private"; who=[]
for s in d.get("Statement",[]):
    if s.get("Effect")!="Allow": continue
    p=s.get("Principal")
    flat=[p] if isinstance(p,str) else (list(p.values()) if isinstance(p,dict) else [])
    vals=[v for x in flat for v in (x if isinstance(x,list) else [x])]
    if "*" in vals: worst="public"
    else:
        who+= [str(v) for v in vals]; worst = "shared" if worst!="public" else worst
print(worst+"|"+",".join(sorted(set(who))))')
      case "${res%%|*}" in
        public) bad "$name  [$mut]  repository policy allows Principal * -- ANONYMOUS PULL" ;;
        shared) warn "$name  [$mut]  shared with: ${res#*|}" ;;
        *)      ok   "$name  [$mut]  policy present, account-only" ;;
      esac
    fi
    [ "$mut" != IMMUTABLE ] && warn "  ^ tags are MUTABLE -- a pinned tag can be moved under a running fleet"
  done <<< "$repos"
done
[ "$found" = 0 ] && warn "no private repositories found (wrong profile or region?)"

echo "== verdict =="
[ $rc = 0 ] && echo "  no public exposure found" || echo "  PUBLIC EXPOSURE above -- fix before shipping"
exit $rc
