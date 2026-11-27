#!/usr/bin/env bash
#
# verify-with-my-cert.sh -- run the access checks as the TEAM would see them,
# using your own Roles Anywhere certificate.
#
# Your .pem is a valid test subject even though verify-llm-access.sh warns
# against "your own cert": the warning is about testing with ADMIN credentials,
# which mask everything. Driving the cert through the llm profile/role ARNs
# assumes vd-llm-user-rolesanywhere and nothing else, so what you see is exactly
# what an engineer gets. Your cert carries OU=vd-dataplatform-ssh-access, which
# is what the trust policy accepts, so this is representative.
#
# Writes a THROWAWAY config and points AWS_CONFIG_FILE at it. ~/.aws/config is
# not touched -- nothing here should leave a permanent [profile llm] behind
# before the boundary has actually been proven.
#
set -euo pipefail

ACCOUNT=732453274469
RA_REGION=ap-southeast-1
ROLE_ARN="arn:aws:iam::${ACCOUNT}:role/vd-llm-user-rolesanywhere"
TRUST_ANCHOR="arn:aws:rolesanywhere:${RA_REGION}:${ACCOUNT}:trust-anchor/39b79052-e90f-4762-aade-952a1a2c065b"
CERT="${LLM_CERT:-$HOME/.aws/ra/haipvh.pem}"
KEY="${LLM_KEY:-$HOME/.aws/ra/haipvh.key}"
here="$(cd "$(dirname "$0")" && pwd)"

[ -r "$CERT" ] || { echo "no cert at $CERT (set LLM_CERT=)" >&2; exit 1; }
[ -r "$KEY" ]  || { echo "no key at $KEY (set LLM_KEY=)" >&2; exit 1; }

# Profile ARN: take it as $1, else look it up with whatever creds are active.
PROFILE_ARN="${1:-}"
if [ -z "$PROFILE_ARN" ]; then
  echo "==> looking up the vd-llm-user profile ARN (needs admin creds)"
  PROFILE_ARN="$(aws rolesanywhere list-profiles --region "$RA_REGION" \
    --query "profiles[?contains(roleArns, '${ROLE_ARN}')].profileArn | [0]" \
    --output text 2>/dev/null || true)"
fi
if [ -z "$PROFILE_ARN" ] || [ "$PROFILE_ARN" = "None" ]; then
  echo "could not resolve the profile ARN." >&2
  echo "  Either run 'aws login' first, or pass it:" >&2
  echo "  $0 arn:aws:rolesanywhere:${RA_REGION}:${ACCOUNT}:profile/<uuid>" >&2
  exit 1
fi
echo "    profile-arn = $PROFILE_ARN"

echo "==> checking your cert's OU against the trust policy"
SUBJ="$(openssl x509 -in "$CERT" -noout -subject)"
echo "    $SUBJ"
case "$SUBJ" in
  *OU=vd-dataplatform-ssh-access*|*OU=vd-dataplatform-llm-user*) ;;
  *) echo "    WARNING: OU is not one the trust policy accepts -- AssumeRole will fail" >&2 ;;
esac
if ! openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null 2>&1; then
  echo "    WARNING: certificate has EXPIRED" >&2
fi

TMPCFG="$(mktemp -t llm-verify-config.XXXXXX)"
trap 'rm -f "$TMPCFG"' EXIT
cat > "$TMPCFG" <<CFG
[profile llm]
region = ap-northeast-1
output = json
credential_process = /usr/local/bin/aws_signing_helper credential-process --certificate ${CERT} --private-key ${KEY} --trust-anchor-arn ${TRUST_ANCHOR} --profile-arn ${PROFILE_ARN} --role-arn ${ROLE_ARN}
CFG

echo "==> assuming the role with your cert"
export AWS_CONFIG_FILE="$TMPCFG"
unset AWS_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN 2>/dev/null || true
if ! aws --profile llm sts get-caller-identity --output json 2>&1 | sed 's/^/    /'; then
  echo >&2
  echo "AssumeRole failed. Most likely causes, in order:" >&2
  echo "  1. attribute mappings missing  -> ./fix-attribute-mappings.sh" >&2
  echo "  2. cert OU not accepted by rolesanywhere-llm-trust-policy.json" >&2
  echo "  3. profile or trust anchor disabled" >&2
  exit 1
fi

echo
echo "==> running the boundary checks as this role"
exec "${here}/verify-llm-access.sh" llm
