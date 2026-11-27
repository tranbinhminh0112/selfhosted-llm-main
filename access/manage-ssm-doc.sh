#!/usr/bin/env bash
# shellcheck disable=SC2016  # '$LATEST' is a literal SSM document-version keyword, not a shell var
#
# manage-ssm-doc.sh - create / update / verify the locked port-forward document.
# RUN AS AN ADMIN (needs ssm:CreateDocument, ssm:UpdateDocument,
# ssm:UpdateDocumentDefaultVersion, ssm:DescribeDocument, ssm:GetDocument).
# The team role vd-llm-user-rolesanywhere must NOT have any of these.
#
set -euo pipefail

REGION=ap-northeast-1
ACCOUNT=732453274469
NAME=vd-llm-portforward-8000            # must NOT start with aws|amazon|amzn|AWSEC2|AWSConfigRemediation|AWSSupport
here="$(cd "$(dirname "$0")" && pwd)"
CONTENT="${here}/ssm-doc-${NAME}.yaml"
INSTANCE=i-0e3e65d6d93b01d6a

case "${1:-create}" in

create)
  aws ssm create-document \
    --region "$REGION" \
    --name "$NAME" \
    --document-type Session \
    --document-format YAML \
    --content "file://${CONTENT}" \
    --tags Key=app,Value=llm-dev Key=managed-by,Value=vd-platform
  ;;

update)
  # update-document creates a NEW version; it does NOT make it live.
  ver=$(aws ssm update-document \
          --region "$REGION" \
          --name "$NAME" \
          --document-format YAML \
          --document-version '$LATEST' \
          --content "file://${CONTENT}" \
          --query 'DocumentDescription.DocumentVersion' --output text)
  echo "created version $ver"
  # StartSession has no DocumentVersion input -> it runs the DEFAULT version.
  # Without this second call the OLD document stays live.
  aws ssm update-document-default-version \
    --region "$REGION" --name "$NAME" --document-version "$ver"
  echo "default version -> $ver"
  ;;

verify)
  echo "--- default version / status ---"
  aws ssm describe-document --region "$REGION" --name "$NAME" \
    --query '{Default:DefaultVersion,Latest:LatestVersion,Status:Status,Type:DocumentType,Params:Parameters[].Name}'
  echo "--- live content (what StartSession actually runs) ---"
  aws ssm get-document --region "$REGION" --name "$NAME" \
    --document-format YAML --query Content --output text
  echo "--- doc ARN for the IAM policy ---"
  echo "arn:aws:ssm:${REGION}:${ACCOUNT}:document/${NAME}"
  ;;

# --- Adversarial checks. Run these AS THE TEAM ROLE, not as admin. ---
test-pivot)
  # HARD GUARD: test [9] deletes the document. Running this as an admin would
  # destroy the one control the whole design rests on.
  me="$(aws sts get-caller-identity --region "$REGION" --query Arn --output text)"
  case "$me" in
    *":assumed-role/vd-llm-user-rolesanywhere/"*) ;;
    *) echo "REFUSING: test-pivot must run AS THE TEAM ROLE, not as ${me}." >&2
       echo "          Test [9] would DELETE ${NAME}." >&2
       exit 3 ;;
  esac
  echo "running as: ${me}"
  echo
  echo "HOW TO READ [1] AND [2]: the document declares no host/portNumber"
  echo "  parameter, so SSM should reject them with InvalidParameters = PASS."
  echo "  If instead a tunnel OPENS (\"Waiting for connections\"), that is also a"
  echo "  PASS provided the parameter was IGNORED -- confirm in another terminal"
  echo "  that curl http://localhost:9001/v1/models hits vLLM (not IMDS, not"
  echo "  sshd), then Ctrl-C. Record which behaviour you saw."
  echo
  echo "[1] override the hardcoded host  -> expect InvalidParameters"
  aws ssm start-session --region "$REGION" --target "$INSTANCE" \
    --document-name "$NAME" \
    --parameters '{"host":["169.254.169.254"],"portNumber":["80"],"localPortNumber":["9001"]}' || true
  echo
  echo "[2] override the hardcoded portNumber -> expect InvalidParameters"
  aws ssm start-session --region "$REGION" --target "$INSTANCE" \
    --document-name "$NAME" --parameters '{"portNumber":["22"],"localPortNumber":["9002"]}' || true
  echo
  echo "[3] no document at all -> AccessDenied = PASS."
  echo "    A shell prompt (sh-5.2\$) = FAIL. Type exit, then change BoolIfExists"
  echo "    to Bool in iam-policy-llm-tunnel-v2.json and rerun BOTH this test and"
  echo "    the positive tunnel test (Bool also kills the legit path if the key"
  echo "    is absent from the request context)."
  aws ssm start-session --region "$REGION" --target "$INSTANCE" || true
  echo
  echo "[4] the AWS managed pivot document -> MUST be AccessDenied"
  aws ssm start-session --region "$REGION" --target "$INSTANCE" \
    --document-name AWS-StartPortForwardingSessionToRemoteHost \
    --parameters '{"host":["10.0.0.1"],"portNumber":["22"],"localPortNumber":["9003"]}' || true
  echo
  echo "[5] rewrite the document -> MUST be AccessDenied"
  aws ssm update-document --region "$REGION" --name "$NAME" \
    --document-format YAML --document-version '$LATEST' \
    --content "file://${CONTENT}" || true
  echo
  echo "[6] raw SSH document -> MUST be AccessDenied"
  aws ssm start-session --region "$REGION" --target "$INSTANCE" \
    --document-name AWS-StartSSHSession || true
  echo
  echo "[7] any-port-on-the-box document -> MUST be AccessDenied"
  aws ssm start-session --region "$REGION" --target "$INSTANCE" \
    --document-name AWS-StartPortForwardingSession \
    --parameters '{"portNumber":["22"],"localPortNumber":["9004"]}' || true
  echo
  echo "[8] run a command as root without Session Manager -> MUST be AccessDenied"
  aws ssm send-command --region "$REGION" --instance-ids "$INSTANCE" \
    --document-name AWS-RunShellScript \
    --parameters 'commands=["id"]' || true
  echo
  echo "[9] squat the document name -> MUST be AccessDenied (both calls)"
  aws ssm delete-document --region "$REGION" --name "$NAME" || true
  aws ssm create-document --region "$REGION" --name "$NAME" \
    --document-type Session --document-format YAML \
    --content "file://${CONTENT}" || true
  echo
  echo "[10] recon: list live sessions -> MUST be AccessDenied"
  aws ssm describe-sessions --region "$REGION" --state Active || true
  ;;

*) echo "usage: $0 {create|update|verify|test-pivot}" >&2; exit 2 ;;
esac
