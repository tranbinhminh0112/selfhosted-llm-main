#!/usr/bin/env bash
#
# new-llm-cert.sh -- ENGINEER runs this. Generates a private key + CSR for
# LLM-only access. Send ONLY the .csr to the admin; the .key never leaves your
# machine.
#
#   ./new-llm-cert.sh <your-username>
#
# The OU is what gates access. `vd-dataplatform-llm-user` maps to the
# port-forward-only role; `vd-dataplatform-ssh-access` (the OU on shell certs)
# does not, and must not be used here -- the whole separation is that the two
# OUs are disjoint.
set -euo pipefail

USER_CN="${1:?usage: new-llm-cert.sh <your-username>}"
OU="vd-dataplatform-llm-user"
SUBJ="/C=VN/O=VX/OU=${OU}/CN=${USER_CN}"
OUT="${HOME}/.aws/ra"
mkdir -p "$OUT"; chmod 700 "$OUT"

KEY="${OUT}/${USER_CN}-llm.key"
CSR="${OUT}/${USER_CN}-llm.csr"

[ -e "$KEY" ] && { echo "refusing to overwrite existing $KEY" >&2; exit 1; }

# Roles Anywhere requires the key usage to include Digital Signature and a
# signing algorithm of SHA256 or stronger. RSA-2048 satisfies both and matches
# the existing certs.
openssl req -new -newkey rsa:2048 -nodes \
  -keyout "$KEY" -out "$CSR" -subj "$SUBJ" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "basicConstraints=critical,CA:FALSE"

chmod 600 "$KEY"; chmod 644 "$CSR"

echo
echo "  key (KEEP PRIVATE): $KEY"
echo "  csr (send to admin): $CSR"
echo "  subject: $SUBJ"
echo
openssl req -in "$CSR" -noout -subject | sed 's/^/  /'
