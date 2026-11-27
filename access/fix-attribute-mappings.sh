#!/usr/bin/env bash
#
# fix-attribute-mappings.sh -- apply (or re-apply) the certificate-field ->
# principal-tag mappings on the vd-llm-user Roles Anywhere profile.
#
# WHY THIS EXISTS SEPARATELY: attribute mappings are NOT part of create-profile
# (that call has no --attribute-mappings parameter; the field appears only in its
# response). They are a distinct API, rolesanywhere:PutAttributeMapping, applied
# after the profile exists. So there is a window where the profile exists with no
# mappings and NOBODY can assume the role -- fails closed, but indistinguishable
# from a misconfiguration. This script closes that window without re-running
# setup-rolesanywhere-llm.sh, whose create-role call would abort on the role that
# already exists.
#
# Safe to run repeatedly: PutAttributeMapping is a PUT, not an append.
#
# Resolves the profile itself rather than taking an ID, because the common way to
# get here is pasting the setup commands by hand, where each command runs in a
# fresh shell and $PROFILE_ID from the previous line is already gone.
#
# It looks up by ROLE ARN first, not by name. A role ARN can belong to only one
# profile -- "Provided role ARNs should be unique across all Profiles" is the
# error when you retry create-profile -- so the role ARN is the reliable key, and
# it still finds the profile if someone named it something else.
#
set -euo pipefail

ACCOUNT="${ACCOUNT:-732453274469}"
RA_REGION="${RA_REGION:-ap-southeast-1}"
PROFILE_NAME="${PROFILE_NAME:-vd-llm-user}"
ROLE_ARN="${ROLE_ARN:-arn:aws:iam::${ACCOUNT}:role/vd-llm-user-rolesanywhere}"

read -r PROFILE_ID FOUND_NAME <<<"$(aws rolesanywhere list-profiles --region "$RA_REGION" \
  --query "profiles[?contains(roleArns, '${ROLE_ARN}')].[profileId,name] | [0]" \
  --output text)"

if [ -z "${PROFILE_ID:-}" ] || [ "$PROFILE_ID" = "None" ]; then
  # Fall back to name, in case the profile exists but points at a different role.
  PROFILE_ID="$(aws rolesanywhere list-profiles --region "$RA_REGION" \
    --query "profiles[?name=='${PROFILE_NAME}'].profileId | [0]" --output text)"
  FOUND_NAME="$PROFILE_NAME"
fi

if [ -z "${PROFILE_ID:-}" ] || [ "$PROFILE_ID" = "None" ]; then
  echo "no Roles Anywhere profile in ${RA_REGION} carries ${ROLE_ARN}," >&2
  echo "and none is named '${PROFILE_NAME}'. create-profile has not run, or it" >&2
  echo "failed. Run setup-rolesanywhere-llm.sh and read its output first." >&2
  exit 1
fi
echo "==> profile ${FOUND_NAME} = ${PROFILE_ID}"

# Map only the specifiers something actually reads. Each one becomes a session
# tag, so a wildcard would bloat every session for no benefit.
#
#   x509Subject/OU  -- the OU gate in the trust policy          REQUIRED
#   x509Subject/CN  -- unused today; lets a future per-person
#                      CN allowlist be a policy-only change
#   x509Issuer/CN   -- the CA gate in the trust policy          REQUIRED
#
# Absent tag + StringEquals = FALSE, so missing either REQUIRED mapping denies
# everyone with nothing in the error naming the cause.
echo "==> mapping x509Subject -> OU, CN"
aws rolesanywhere put-attribute-mapping --region "$RA_REGION" \
  --profile-id "$PROFILE_ID" --certificate-field x509Subject \
  --mapping-rules specifier=OU specifier=CN >/dev/null

echo "==> mapping x509Issuer -> CN"
aws rolesanywhere put-attribute-mapping --region "$RA_REGION" \
  --profile-id "$PROFILE_ID" --certificate-field x509Issuer \
  --mapping-rules specifier=CN >/dev/null

echo "==> mappings now on the profile:"
aws rolesanywhere get-profile --region "$RA_REGION" --profile-id "$PROFILE_ID" \
  --query 'profile.attributeMappings' --output json | sed 's/^/    /'

echo
echo "Expect x509Subject with OU and CN, and x509Issuer with CN."
echo "Next: aws --profile llm sts get-caller-identity   (as an engineer)"
