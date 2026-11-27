#!/usr/bin/env bash
# test-swap-hub-profile.sh -- exercise swap-hub-profile.sh against stub aws + ssh.
#
#     bash ops/iam/test-swap-hub-profile.sh
#
# The stubs keep the hub's live association in a file, so a swap really retires
# the old association id and a rollback has to find the new one -- the exact
# sequence the 2026-09-23 review found broken in the printed runbook.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SUT="$HERE/swap-hub-profile.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
OLD_ARN="arn:aws:iam::732453274469:instance-profile/vd-dataplatform-transform"

cat > "$T/bin/aws" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$S/log"
arg_after() { flag=$1; shift; while [ $# -gt 0 ]; do [ "$1" = "$flag" ] && { echo "$2"; return; }; shift; done; }
case "$*" in
  "ec2 describe-iam-instance-profile-associations "*) cat "$S/assoc" ;;
  "ec2 replace-iam-instance-profile-association "*)
    old=$(arg_after --association-id "$@"); spec=$(arg_after --iam-instance-profile "$@")
    read -r live _ < "$S/assoc"
    [ "$old" = "$live" ] || { echo "InvalidAssociationID.NotFound: $old" >&2; exit 254; }
    n=$(( $(cat "$S/seq") + 1 )); echo "$n" > "$S/seq"
    case "$spec" in
      Name=*) arn="arn:aws:iam::732453274469:instance-profile/${spec#Name=}" ;;
      Arn=*)  arn="${spec#Arn=}" ;;
    esac
    echo "iip-assoc-$n $arn" > "$S/assoc"; echo "iip-assoc-$n" ;;
  "iam get-instance-profile "*)
    p=$(arg_after --instance-profile-name "$@"); [ -f "$S/profile.$p" ] && cat "$S/profile.$p" || exit 254 ;;
  "iam list-attached-role-policies "*) r=$(arg_after --role-name "$@"); cat "$S/attached.$r" 2>/dev/null ;;
  "iam list-role-policies "*)          r=$(arg_after --role-name "$@"); cat "$S/inline.$r" 2>/dev/null ;;
  "ssm describe-instance-information "*) echo Online ;;
esac
exit 0
SH
cat > "$T/bin/ssh" <<'SH'
#!/bin/sh
read -r _ arn < "$S/assoc"; p=${arn##*/}
echo "arn:aws:sts::732453274469:assumed-role/$(cat "$S/profile.$p")/i-0e3e65d6d93b01d6a"
SH
chmod +x "$T/bin/aws" "$T/bin/ssh"

setup() {  # fresh world: hub on vd-dataplatform-transform, hunter role complete
  rm -rf "$T/s"; mkdir -p "$T/s"; S="$T/s"
  echo 1 > "$S/seq"
  echo "iip-assoc-1 $OLD_ARN" > "$S/assoc"
  echo vd-dataplatform-transform > "$S/profile.vd-dataplatform-transform"
  echo glm-fleet-hunter > "$S/profile.glm-fleet-hunter"
  echo "AmazonSSMManagedInstanceCore CloudWatchAgentServerPolicy" > "$S/attached.vd-dataplatform-transform"
  echo "AmazonSSMManagedInstanceCore CloudWatchAgentServerPolicy" > "$S/attached.glm-fleet-hunter"
  : > "$S/log"
}
sut() { env PATH="$T/bin:$PATH" S="$S" STATE="$S/rollback" VERIFY_TIMEOUT=5 "$@" > "$S/out" 2>&1; }
replaced() { grep -c "replace-iam-instance-profile-association" "$S/log"; }

fails=0
ok()  { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; sed 's/^/        /' "$S/out"; fails=$((fails + 1)); }

echo "arguments"
setup; sut bash "$SUT" --aply; [ $? = 2 ] && [ ! -s "$S/log" ] && ok "typo rejected before any call" || bad "typo not rejected"

echo "preflight changes nothing"
setup; echo "SomeS3Access" >> "$S/attached.vd-dataplatform-transform"
sut bash "$SUT"; rc=$?
[ "$rc" = 0 ] && [ "$(replaced)" = 0 ] && ok "no swap" || bad "preflight swapped (rc=$rc)"
grep -q "SomeS3Access" "$S/out" && ok "reports the grant the hub would lose" || bad "extra grant not reported"

echo "refusals that prevent a lockout"
setup; : > "$S/profile.glm-fleet-hunter"
sut bash "$SUT" --apply; rc=$?
[ "$rc" != 0 ] && [ "$(replaced)" = 0 ] && [ ! -f "$S/rollback" ] && ok "empty new profile: refused" || bad "swapped onto an empty profile"
setup; echo "CloudWatchAgentServerPolicy" > "$S/attached.glm-fleet-hunter"
sut bash "$SUT" --apply; rc=$?
[ "$rc" != 0 ] && [ "$(replaced)" = 0 ] && ok "new role without SSM: refused" || bad "swapped onto a role without SSM"
setup; echo "SomeS3Access" >> "$S/attached.vd-dataplatform-transform"
sut bash "$SUT" --apply; rc=$?
[ "$rc" != 0 ] && [ "$(replaced)" = 0 ] && ok "unmirrored grant: refused" || bad "swapped despite a lost grant"
setup; echo "legacy-inline" > "$S/inline.vd-dataplatform-transform"
sut bash "$SUT" --apply; rc=$?
[ "$rc" != 0 ] && [ "$(replaced)" = 0 ] && ok "inline policy on old role: refused" || bad "swapped despite an inline policy"
sut env FORCE=1 bash "$SUT" --apply; rc=$?
[ "$rc" = 0 ] && [ "$(replaced)" = 1 ] && ok "FORCE=1 overrides" || bad "FORCE=1 did not proceed (rc=$rc)"

echo "apply, then roll back -- the sequence the old runbook got wrong"
setup
sut bash "$SUT" --apply; rc=$?
[ "$rc" = 0 ] && ok "apply exit 0" || bad "apply exit $rc"
grep -q "^old_profile_arn=$OLD_ARN$" "$S/rollback" 2>/dev/null && ok "old profile ARN recorded" || bad "rollback state missing"
grep -q "replace-iam-instance-profile-association.*iip-assoc-1.*Name=glm-fleet-hunter" "$S/log" \
  && ok "swapped the live association iip-assoc-1" || bad "wrong association swapped"
read -r live _ < "$S/assoc"; [ "$live" = iip-assoc-2 ] && ok "iip-assoc-1 is now retired" || bad "stub did not retire"
: > "$S/log"
sut bash "$SUT" --rollback; rc=$?
[ "$rc" = 0 ] && ok "rollback exit 0" || bad "rollback exit $rc"
grep -q "replace-iam-instance-profile-association.*iip-assoc-2.*Arn=$OLD_ARN" "$S/log" \
  && ok "rollback used the CURRENT association and the recorded ARN" || bad "rollback used a stale id or a name"
read -r _ arn < "$S/assoc"; [ "$arn" = "$OLD_ARN" ] && ok "hub is back on vd-dataplatform-transform" || bad "hub not restored"

echo "already swapped is a no-op"
: > "$S/log"; echo "iip-assoc-9 arn:aws:iam::732453274469:instance-profile/glm-fleet-hunter" > "$S/assoc"
sut bash "$SUT" --apply; rc=$?
[ "$rc" = 0 ] && [ "$(replaced)" = 0 ] && ok "nothing replaced" || bad "re-swapped (rc=$rc)"

echo
if [ "$fails" -ne 0 ]; then echo "$fails FAILED"; exit 1; fi
echo "all cases passed"
