#!/usr/bin/env bash
# test-create-launch-templates.sh -- exercise create-launch-templates.sh against a stub aws.
#
#     bash ops/fleet/migrate/test-create-launch-templates.sh
#
# No AWS: `aws` is a stub on PATH that records every call and answers from env
# vars. Each case is a failure the 2026-09-23 review found, or a property the
# hunter's IAM policy depends on.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SUT="$HERE/create-launch-templates.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

cat > "$T/bin/aws" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB_LOG"
case "$*" in
  *"iam get-instance-profile"*) [ "${STUB_PROFILE:-present}" = present ] && echo '{}' || exit 254 ;;
  *"describe-images"*)          echo ami-0test ;;
  *"describe-vpcs"*)            echo vpc-0test ;;
  *"describe-security-groups"*) echo sg-0test ;;
  *"describe-launch-templates"*)
    if [ -n "${STUB_LT:-}" ]; then echo "$STUB_LT"; else echo "NotFound" >&2; exit 254; fi ;;
  *"create-launch-template-version"*)
    if [ "${STUB_VER_FAIL:-0}" = 1 ]; then echo "An error occurred (UnauthorizedOperation)" >&2; exit 254; fi
    echo 7 ;;
  *"modify-launch-template"*)   echo '{}' ;;
  *"create-launch-template "*)  echo lt-0new ;;
esac
exit 0
SH
chmod +x "$T/bin/aws"

fails=0
ok()   { echo "  ok    $1"; }
bad()  { echo "  FAIL  $1"; fails=$((fails + 1)); }

sut() {  # extra env... -- args...
  : > "$T/log"
  env PATH="$T/bin:$PATH" STUB_LOG="$T/log" REGIONS=ap-northeast-1 "$@" > "$T/out" 2>&1
}

echo "arguments"
for a in --dryrun -n extra; do
  sut bash "$SUT" "$a"; rc=$?
  if [ "$rc" = 2 ] && ! grep -q "create-launch-template" "$T/log"; then ok "'$a' rejected, nothing called"
  else bad "'$a' not rejected (rc=$rc)"; fi
done

echo "the instance profile must exist before a template names it"
sut STUB_PROFILE=absent bash "$SUT"; rc=$?
if [ "$rc" != 0 ] && ! grep -q "launch-template" "$T/log"; then ok "missing profile: exit $rc before touching any template"
else bad "missing profile did not stop the run (rc=$rc)"; fi

echo "a failed version create must not re-pin the default or report success"
sut STUB_LT=lt-0old STUB_VER_FAIL=1 bash "$SUT"; rc=$?
if [ "$rc" != 0 ]; then ok "exit $rc"; else bad "exited 0 after a failed update"; fi
if grep -q "modify-launch-template" "$T/log"; then bad "default re-pinned after the failure"; else ok "default left alone"; fi
if grep -q "create-tags.*lt-0old" "$T/log"; then bad "template tagged as if updated"; else ok "template not tagged"; fi

echo "a good update pins the NEW version by number and tags the template"
sut STUB_LT=lt-0old bash "$SUT"; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || { bad "exit $rc"; sed 's/^/        /' "$T/out"; }
grep -q -- "modify-launch-template.*--default-version 7" "$T/log" && ok "default set to version 7" \
  || bad "default not set to the created version: $(grep modify "$T/log")"
grep -q -- '--default-version \$Latest' "$T/log" && bad "still uses \$Latest" || ok "never \$Latest"
grep -q "create-tags.*lt-0old.*glm-fleet,Value=v1" "$T/log" && ok "template tagged glm-fleet=v1 (from the rendered policy)" \
  || bad "template not tagged glm-fleet=v1"

echo "glm-fleet goes on the TEMPLATE only, never on what it launches"
data=$(cat "$T/log")   # the JSON argument spans many lines of the log
if echo "$data" | grep -q '"glm-fleet"'; then bad "launch data tags something with glm-fleet (hunter would adopt hand workers)"
else ok "no glm-fleet in the instance/spot/volume tags"; fi
if echo "$data" | grep -q '"ResourceType": "spot-instances-request"' \
   && echo "$data" | tr -d '\n' | grep -q '"spot-instances-request",[^]]*"glm-role", "Value": "worker"'; then
  ok "spot request tagged glm-role=worker (the policy's RequestTag condition)"
else bad "spot request not tagged glm-role=worker"; fi

echo "FLEET_TAG cannot be overridden from the environment"
sut STUB_LT=lt-0old FLEET_TAG=v2 bash "$SUT"
grep -q "glm-fleet,Value=v2" "$T/log" && bad "env override leaked into the template tag" || ok "override ignored"

echo "--dry-run shows every step, including the one that moves the default"
sut STUB_LT=lt-0old bash "$SUT" --dry-run; rc=$?
grep -q "would: aws ec2 modify-launch-template" "$T/out" && ok "modify-launch-template shown" \
  || bad "modify-launch-template hidden in dry-run"
grep -qE "^ec2 (create-launch-template-version|modify-launch-template|create-tags)" "$T/log" \
  && bad "dry-run called a mutating API" || ok "no mutating call made"

echo
if [ "$fails" -ne 0 ]; then echo "$fails FAILED"; exit 1; fi
echo "all cases passed"
