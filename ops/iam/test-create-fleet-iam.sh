#!/usr/bin/env bash
# test-create-fleet-iam.sh -- exercise create-fleet-iam.sh against a stub aws.
#
#     bash ops/iam/test-create-fleet-iam.sh
#
# No AWS. The stub records every call and answers get-role / get-instance-profile
# from env vars, so each case can describe a half-finished earlier run.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SUT="$HERE/create-fleet-iam.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

# STUB_ROLES:    space-separated role names that exist
# STUB_PROFILES: space-separated "profile=role" pairs; "profile=" means an empty profile
cat > "$T/bin/aws" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB_LOG"
arg_after() { flag=$1; shift; while [ $# -gt 0 ]; do [ "$1" = "$flag" ] && { echo "$2"; return; }; shift; done; }
case "$*" in
  "iam get-role "*)
    n=$(arg_after --role-name "$@")
    case " ${STUB_ROLES:-} " in *" $n "*) echo '{}';; *) exit 254;; esac ;;
  "iam get-instance-profile "*)
    n=$(arg_after --instance-profile-name "$@")
    for pair in ${STUB_PROFILES:-}; do
      if [ "${pair%%=*}" = "$n" ]; then
        case "$*" in *RoleName*) echo "${pair#*=}";; *) echo '{}';; esac
        exit 0
      fi
    done
    exit 254 ;;
esac
exit 0
SH
chmod +x "$T/bin/aws"

fails=0
ok()  { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); }
sut() { : > "$T/log"; env PATH="$T/bin:$PATH" STUB_LOG="$T/log" "$@" > "$T/out" 2>&1; }
called() { grep -q -- "$1" "$T/log"; }

echo "arguments"
for a in --dryrun -n extra; do
  sut bash "$SUT" "$a"; rc=$?
  if [ "$rc" = 2 ] && [ ! -s "$T/log" ]; then ok "'$a' rejected before any aws call"
  else bad "'$a' not rejected (rc=$rc)"; fi
done

echo "fresh account: everything is created"
sut bash "$SUT"; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || { bad "exit $rc"; sed 's/^/        /' "$T/out"; }
called "iam create-role --role-name glm-worker" && ok "glm-worker created" || bad "glm-worker not created"
called "iam add-role-to-instance-profile --instance-profile-name glm-fleet-hunter --role-name glm-fleet-hunter" \
  && ok "hunter role put in its profile" || bad "hunter role not added to profile"
called "Key=glm-fleet,Value=v1" && ok "glm-fleet tag from the rendered policy" || bad "glm-fleet tag missing"

echo "the half-finished run the review found: profile exists but is EMPTY"
sut STUB_ROLES="glm-worker glm-fleet-hunter" STUB_PROFILES="glm-worker=glm-worker glm-fleet-hunter=" bash "$SUT"; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || bad "exit $rc"
called "iam add-role-to-instance-profile --instance-profile-name glm-fleet-hunter" \
  && ok "empty hunter profile repaired" || bad "empty profile left empty"
called "iam add-role-to-instance-profile --instance-profile-name glm-worker" \
  && bad "re-added a role already in its profile" || ok "complete worker profile left alone"
called "iam create-instance-profile" && bad "tried to re-create an existing profile" || ok "no profile re-created"

echo "an existing role converges to iam.tf"
called "iam update-role --role-name glm-fleet-hunter --description" && ok "description converged" || bad "description not converged"
called "iam update-assume-role-policy --role-name glm-fleet-hunter" && ok "trust policy converged" || bad "trust not converged"
called "iam tag-role --role-name glm-fleet-hunter" && ok "role tags converged" || bad "role tags not converged"
called "iam tag-instance-profile --instance-profile-name glm-fleet-hunter" && ok "profile tags converged" || bad "profile tags not converged"
called "iam create-role" && bad "tried to re-create an existing role" || ok "no role re-created"

echo "a profile holding the WRONG role stops the run"
sut STUB_ROLES="glm-worker" STUB_PROFILES="glm-worker=someone-else" bash "$SUT"; rc=$?
[ "$rc" != 0 ] && ok "exit $rc" || bad "continued with a profile holding someone-else"

echo "--dry-run mutates nothing"
sut bash "$SUT" --dry-run; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || bad "exit $rc"
grep -qE "^iam (create|put|attach|update|tag|add)-" "$T/log" && bad "dry-run made a mutating call" || ok "only reads were made"
grep -q "would: aws iam create-role" "$T/out" && ok "planned calls printed" || bad "nothing printed"

echo
if [ "$fails" -ne 0 ]; then echo "$fails FAILED"; exit 1; fi
echo "all cases passed"
