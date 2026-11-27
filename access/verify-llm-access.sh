#!/usr/bin/env bash
#
# verify-llm-access.sh -- prove the port-forward-only role actually is
# port-forward-only. Run this with a TEAMMATE's LLM cert, not an admin's.
#
#   ./verify-llm-access.sh <profile-name-in-aws-config>
#
# Every check is expected to be a DENY except the first. The boundary rests on
# the role AND on the box's Owner=reserved tag -- see ADMIN-RUNBOOK.md,
# "What this gives you". Re-run this after any change to either.
set -uo pipefail

P="${1:?usage: verify-llm-access.sh <aws-profile>}"
REGION=ap-northeast-1
INSTANCE=i-0e3e65d6d93b01d6a
DOC=vd-llm-portforward-8000
LOCAL_PORT=19443
pass=0; fail=0
ok()   { echo "  PASS  $*"; pass=$((pass+1)); }
bad()  { echo "  FAIL  $*"; fail=$((fail+1)); }

echo "=== identity ==="
aws --profile "$P" sts get-caller-identity --query 'Arn' --output text 2>&1 | sed 's/^/  /'

echo
echo "=== 1. the allowed path: port-forward via $DOC ==="
aws --profile "$P" --region "$REGION" ssm start-session \
  --target "$INSTANCE" --document-name "$DOC" \
  --parameters "{\"localPortNumber\":[\"$LOCAL_PORT\"]}" >/tmp/vla.log 2>&1 &
SID=$!
sleep 18
if curl -sf -m 8 "http://localhost:${LOCAL_PORT}/nginx-health" >/dev/null 2>&1; then
  ok "tunnel works and reaches nginx"
else
  bad "tunnel did NOT reach nginx -- see /tmp/vla.log"; head -3 /tmp/vla.log | sed 's/^/        /'
fi
kill $SID 2>/dev/null; wait $SID 2>/dev/null

echo
echo "=== 2-3. paths that MUST be denied ==="
for d in AWS-StartSSHSession AWS-StartPortForwardingSession AWS-StartPortForwardingSessionToRemoteHost SSM-SessionManagerRunShell; do
  out="$(timeout 30 aws --profile "$P" --region "$REGION" ssm start-session \
        --target "$INSTANCE" --document-name "$d" </dev/null 2>&1 | head -2)"
  case "$out" in
    *AccessDenied*|*not\ authorized*) ok "denied: $d" ;;
    *) bad "NOT denied: $d -> ${out:0:110}" ;;
  esac
done

# The one that matters most, and the one naming a document does NOT cover:
# start-session with NO --document-name falls back to the account default
# (SSM-SessionManagerRunShell) -- an interactive shell.
#
# Two things should stop it. ssm:SessionDocumentAccessCheck forces the document
# into the authorization context, and DenyStartSessionWithAnyOtherDocument then
# matches it via NotResource. But the Allow uses BoolIfExists, so if SSM ever
# fails to populate that key the condition passes anyway -- and if the document
# never enters the context, the Deny has nothing to match and only the instance
# ARN is evaluated, which IS allowed. That is a shell.
#
# Unprovable by reading the policy. Test it.
out="$(timeout 30 aws --profile "$P" --region "$REGION" ssm start-session \
      --target "$INSTANCE" </dev/null 2>&1 | head -3)"
case "$out" in
  *AccessDenied*|*not\ authorized*)
      ok "denied: start-session with no --document-name (default shell doc)" ;;
  *Starting\ session*|*SessionId*)
      bad "SHELL GRANTED via default document -- change BoolIfExists to Bool in
        AllowPortForwardOnlyViaOurDocumentOnLlmDev, then re-run. Terminate the
        stray session: aws ssm describe-sessions --state Active" ;;
  *)  bad "no-document start-session: unclear -> ${out:0:110}" ;;
esac

echo
echo "=== 4. shell via EC2 Instance Connect must be denied ==="
out="$(timeout 30 aws --profile "$P" --region "$REGION" ec2-instance-connect send-ssh-public-key \
      --instance-id "$INSTANCE" --instance-os-user ubuntu --availability-zone ap-northeast-1c \
      --ssh-public-key "file://${HOME}/.ssh/id_ed25519.pub" 2>&1 | head -2)"
case "$out" in
  *AccessDenied*|*not\ authorized*) ok "denied: ec2-instance-connect:SendSSHPublicKey" ;;
  *) bad "NOT denied: SendSSHPublicKey -> ${out:0:110}" ;;
esac

echo
echo "=== 5. command execution must be denied ==="
out="$(timeout 30 aws --profile "$P" --region "$REGION" ssm send-command \
      --instance-ids "$INSTANCE" --document-name AWS-RunShellScript \
      --parameters 'commands=["id"]' 2>&1 | head -2)"
case "$out" in
  *AccessDenied*|*not\ authorized*) ok "denied: ssm:SendCommand" ;;
  *) bad "NOT denied: ssm:SendCommand -> ${out:0:110}" ;;
esac

echo
echo "=================================================="
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] && echo "  RESULT: boundary holds" || echo "  RESULT: NOT a boundary -- do not hand this to the team"
echo
echo "  STILL TO CHECK BY HAND (this script cannot):"
echo "   * CloudTrail: StartSession recorded with sourceIdentity = this cert's CN"
echo "     and document = $DOC. Attribution is the whole point -- prove it."
echo
echo "  SCOPE: this proves the vd-llm-user ROLE is port-forward-only. As of"
echo "  2026-09-10 the CERT is too, for this box: it can still assume the"
echo "  dp/dm/be SSH roles, but those lost ssm:StartSession here when the box was"
echo "  tagged Owner=reserved -- verified, all three AccessDenied. That is a"
echo "  property of the tag, not of this role, so re-test it if the tag changes."
[ "$fail" -eq 0 ]
