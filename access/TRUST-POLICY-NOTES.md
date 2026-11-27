# Notes on `rolesanywhere-llm-trust-policy.json`

## The OU list accepts the certs the team already has

```json
"aws:PrincipalTag/x509Subject/OU": [
  "vd-dataplatform-ssh-access",
  "vd-dataplatform-llm-user"
]
```

`StringEquals` with an array is an OR.

* `vd-dataplatform-ssh-access` — the OU on today's certs. Listing it is what
  makes cert reuse work, and it is a **deliberate trade-off, not an oversight**.
  It also means an LLM tunnel user still satisfies the SSH role's trust policy,
  so the role's tight scoping is defence in depth, not a boundary. Full reasoning
  in `ADMIN-RUNBOOK.md`, "What this gives you, and what it does not".
* `vd-dataplatform-llm-user` — kept so LLM-only certs work with no policy change
  if the CA private key ever becomes available. `unused/new-llm-cert.sh` and
  `unused/sign-llm-cert.sh` still produce them.

An earlier draft used the wildcard `vd-dataplatform-*`. Avoid going back to it
even though the effect today is similar: the wildcard silently admits any future
OU under that prefix, including ones minted for unrelated systems. The explicit
list fails closed when someone adds a new OU.

## Both conditions are `StringEquals`, and both require attribute mappings

Attribute mapping is per-PROFILE. If a certificate field is not mapped, the
principal tag is simply absent, and per the AWS docs a `StringEquals` condition
on an absent tag evaluates **false** — the trust policy then denies everyone,
with no obvious error.

**Mappings are a separate API call.** `create-profile` has no
`--attribute-mappings` parameter — `attributeMappings` appears only in the
*response* structure, which is what makes the mistake easy. Set them after
creation:

    aws rolesanywhere put-attribute-mapping --profile-id <uuid> \
      --certificate-field x509Subject --mapping-rules specifier=OU specifier=CN
    aws rolesanywhere put-attribute-mapping --profile-id <uuid> \
      --certificate-field x509Issuer  --mapping-rules specifier=CN

Note `--profile-id` takes the UUID, not the ARN. `setup-rolesanywhere-llm.sh`
extracts it from the create-profile response.

We map named specifiers rather than a wildcard: `x509Subject/OU` and
`x509Issuer/CN` are what the trust policy reads, and `x509Subject/CN` is mapped
too so a future per-person condition (a CN allowlist) needs no profile change.
Each mapped specifier becomes a session tag, so mapping only what is used keeps
the session small.

Between `create-profile` and the first `put-attribute-mapping` the profile exists
with no mappings and nobody can assume the role. That window fails closed, which
is the right direction, but it does mean a half-finished run looks identical to a
misconfigured one.

Note the inverse trap: `StringNotEquals` on an absent tag evaluates **true**, so
a deny written that way would silently not apply.

## The issuer condition is doing real work

`x509Issuer/CN = VX Roles Anywhere CA` is the only thing tying these
certs to our CA. The trust anchor in `aws:SourceArn` pins which anchor may broker
the assumption, but if that anchor's bundle is ever extended with a second CA,
the issuer condition is what stops certs from the new one assuming this role.
Keep both.
