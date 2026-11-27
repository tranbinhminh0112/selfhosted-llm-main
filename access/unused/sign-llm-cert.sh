#!/usr/bin/env bash
#
# sign-llm-cert.sh -- ADMIN runs this, on the machine holding the CA key.
# Signs an engineer's CSR for LLM-only (port-forward-only) access.
#
#   ./sign-llm-cert.sh <alice-llm.csr> [days]
#
# Refuses to sign unless the CSR carries OU=vd-dataplatform-llm-user. That check
# is the point: signing an LLM cert with the ssh-access OU would silently grant
# the holder a shell, because the SSH role's trust policy matches that OU.
set -euo pipefail

CSR="${1:?usage: sign-llm-cert.sh <csr> [days]}"
DAYS="${2:-365}"
CA_CERT="${CA_CERT:-$HOME/.aws/ra/ca/VXRolesAnywhereCA.pem}"
CA_KEY="${CA_KEY:-$HOME/.aws/ra/ca/VXRolesAnywhereCA.key}"
EXPECT_OU="vd-dataplatform-llm-user"

[ -r "$CSR" ]     || { echo "no such CSR: $CSR" >&2; exit 1; }
[ -r "$CA_CERT" ] || { echo "CA cert not found: $CA_CERT (set CA_CERT=)" >&2; exit 1; }
[ -r "$CA_KEY" ]  || { echo "CA key not found: $CA_KEY (set CA_KEY=)" >&2; exit 1; }

SUBJ="$(openssl req -in "$CSR" -noout -subject)"
echo "  CSR subject: $SUBJ"
case "$SUBJ" in
  *"OU=${EXPECT_OU}"*) ;;
  *) echo >&2
     echo "REFUSING: CSR does not carry OU=${EXPECT_OU}." >&2
     echo "  An LLM cert signed with any other OU may match the SSH role's trust" >&2
     echo "  policy and grant a shell. Have the engineer re-run new-llm-cert.sh." >&2
     exit 1 ;;
esac

OUT="${CSR%.csr}.pem"
EXT="$(mktemp)"
cat > "$EXT" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=clientAuth
EOF

openssl x509 -req -in "$CSR" -CA "$CA_CERT" -CAkey "$CA_KEY" \
  -CAcreateserial -out "$OUT" -days "$DAYS" -sha256 -extfile "$EXT"
rm -f "$EXT"

echo
echo "  signed: $OUT"
openssl x509 -in "$OUT" -noout -subject -issuer -dates | sed 's/^/  /'
echo
echo "  Send $OUT back to the engineer. Their key never left their machine."
