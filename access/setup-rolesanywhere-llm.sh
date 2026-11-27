#!/usr/bin/env bash
#
# setup-rolesanywhere-llm.sh - create the team-wide LLM access role + Roles Anywhere profile.
#
# RUN AS AN ADMIN (needs iam:* and rolesanywhere:*). The Roles Anywhere role used
# for SSH cannot do this.
#
# Reuses the EXISTING trust anchor, which is correct as long as team certs are
# signed by the same CA that anchor already trusts. If you sign with a different
# CA, create a new trust anchor first (see NEW_CA section at the bottom) and swap
# the ARN in both this script and rolesanywhere-llm-trust-policy.json.
#
set -euo pipefail

ACCOUNT=732453274469
RA_REGION=ap-southeast-1          # where the trust anchor / profile live
TRUST_ANCHOR="arn:aws:rolesanywhere:${RA_REGION}:${ACCOUNT}:trust-anchor/39b79052-e90f-4762-aade-952a1a2c065b"
ROLE_NAME=vd-llm-user-rolesanywhere
PROFILE_NAME=vd-llm-user

here="$(cd "$(dirname "$0")" && pwd)"

echo "==> creating role ${ROLE_NAME}"
aws iam create-role \
  --role-name "$ROLE_NAME" \
  --assume-role-policy-document "file://${here}/rolesanywhere-llm-trust-policy.json" \
  --description "Team access to the self-hosted LLM endpoint endpoint via SSM port forwarding" \
  --max-session-duration 43200

echo "==> attaching tunnel permissions"
aws iam put-role-policy \
  --role-name "$ROLE_NAME" \
  --policy-name llm-tunnel \
  --policy-document "file://${here}/iam-policy-llm-tunnel-v2.json"

echo "==> creating Roles Anywhere profile ${PROFILE_NAME}"
# durationSeconds caps the credential lifetime independently of the role's
# max-session-duration; 12h means one cert unlock per working day.
#
# --accept-role-session-name is DELIBERATELY ABSENT. With it, the CLIENT chooses
# its own role session name. Because the whole team shares one role, the session
# name is the ONLY thing distinguishing one engineer from another in CloudTrail
# -- and attribution is the entire justification for this deployment. Without the
# flag, Roles Anywhere derives the session name from the certificate serial, so
# it is CA-asserted rather than self-asserted. Do not add it back for prettier
# CloudTrail.
#
# (An earlier version of this comment claimed the IAM policy scopes
# OpenDataChannel / ResumeSession / TerminateSession to session/${aws:userid}-*.
# It does not -- they are Resource "*". See ADMIN-RUNBOOK.md step 2.)
#
PROFILE_JSON="$(aws rolesanywhere create-profile \
  --region "$RA_REGION" \
  --name "$PROFILE_NAME" \
  --role-arns "arn:aws:iam::${ACCOUNT}:role/${ROLE_NAME}" \
  --duration-seconds 43200 \
  --enabled \
  --output json)"

PROFILE_ID="$(printf '%s' "$PROFILE_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["profile"]["profileId"])')"
PROFILE_ARN="$(printf '%s' "$PROFILE_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["profile"]["profileArn"])')"
echo "    profileId  = $PROFILE_ID"

# Attribute mappings are a SEPARATE API call -- create-profile has no
# --attribute-mappings parameter (it appears only in the RESPONSE structure).
# They are REQUIRED, not optional: mapping is per-PROFILE, and if a certificate
# field is not mapped the principal tag is absent. A StringEquals condition on an
# absent tag evaluates FALSE, so the trust policy would deny EVERYONE -- the role
# and profile both created successfully, and no error pointing at the cause.
#
# Map only the specifiers the trust policy actually reads, plus Subject/CN which
# costs nothing and lets a future per-person condition (a CN allowlist) be added
# without touching the profile:
#   x509Subject/OU  <- the OU gate            (required)
#   x509Subject/CN  <- per-person conditions  (forward-looking)
#   x509Issuer/CN   <- the CA gate            (required)
echo "==> mapping certificate fields to principal tags"
aws rolesanywhere put-attribute-mapping \
  --region "$RA_REGION" --profile-id "$PROFILE_ID" \
  --certificate-field x509Subject --mapping-rules specifier=OU specifier=CN >/dev/null

aws rolesanywhere put-attribute-mapping \
  --region "$RA_REGION" --profile-id "$PROFILE_ID" \
  --certificate-field x509Issuer --mapping-rules specifier=CN >/dev/null

echo "==> mappings now on the profile:"
aws rolesanywhere get-profile --region "$RA_REGION" --profile-id "$PROFILE_ID" \
  --query 'profile.attributeMappings' --output json | sed 's/^/    /'

echo
echo "==> DONE. Give engineers these three ARNs:"
echo "    trust-anchor : ${TRUST_ANCHOR}"
echo "    profile-arn  : ${PROFILE_ARN}"
echo "    role-arn     : arn:aws:iam::${ACCOUNT}:role/${ROLE_NAME}"

# ---------------------------------------------------------------------------
# NEW_CA - only if team certs are signed by a CA the existing anchor does NOT trust:
#
#   aws rolesanywhere create-trust-anchor \
#     --region "$RA_REGION" --name vd-llm-team-ca --enabled \
#     --source 'sourceType=CERTIFICATE_BUNDLE,sourceData={x509CertificateData="'"$(cat your-ca.pem)"'"}'
#
# Then put the NEW trust-anchor ARN in rolesanywhere-llm-trust-policy.json
# (aws:SourceArn) before running this script.
# ---------------------------------------------------------------------------
