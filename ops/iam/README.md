# IAM grants for the GLM box (`i-0e3e65d6d93b01d6a`, ap-northeast-1)

Three principals, three levels. Only one policy lives in this directory; the
team's is attached to a dedicated role and lives in `access/`.

| Principal | Gets | Policy |
|---|---|---|
| `vd-reserved-rolesanywhere-ssh` (`rs`) | full shell as `ubuntu` | `rs-reserved-ssh-llm-box.json` (here) |
| `vd-llm-user-rolesanywhere` (`[profile llm]`) | port-forward to `:8000` only | `access/iam-policy-llm-tunnel-v2.json` |
| `dp` / `dm` / `be` | **nothing on this box** | no change — leave them alone |

## Why dp/dm/be get nothing

They already have nothing: the box is tagged `Owner=reserved`, and those roles
scope `ssm:StartSession` by the `Owner` tag, so the tag change removed their
access. Verified 2026-09-10 — all three return `AccessDenied`, every failure
reading *"because no identity-based policy allows"*, i.e. a missing grant rather
than an explicit deny or an SCP.

**Do not be tempted to add a narrow port-forward grant to those three instead of
using the dedicated role.** It would work today, but the boundary would rest on
the *absence* of any other grant covering this instance. dp/dm/be are shared
roles maintained for the whole Singapore fleet; the day one of them is broadened
— `StartSession` on `instance/*` for some new project — the team silently gains
a shell here, and nothing in this repo would catch it. A dedicated role cannot
drift that way.

The same reasoning is why `access/iam-policy-llm-tunnel-v2.json` must **only**
ever be attached to `vd-llm-user-rolesanywhere`: its
`DenyStartSessionWithAnyOtherDocument` uses `NotResource` naming only this box,
so on a role that also serves other instances it would deny `StartSession`
everywhere else and cut off `gpu1.dp`, `zed.rs` and the rest.

## Why `rs` needs a policy at all, and why it needs two grants

`rs` was denied along with everyone else, but for a second and independent
reason: its grant is scoped to **ap-southeast-1**, and this is the fleet's only
**ap-northeast-1** host. Proof: the identical call against `i-047715f5cf3118753`
in Singapore returns `TargetNotConnected` — passed IAM, failed reachability —
rather than `AccessDenied`. So the policy below names the Tokyo ARN explicitly.

It carries two grants because `ssm-ssh-proxy` needs both. `ssm:StartSession` gets
past the first error; then `ec2-instance-connect:SendSSHPublicKey` fails, because
that is how the proxy pushes an ephemeral key. `ec2:osuser` is pinned to
`ubuntu`.

## Spot workers (`glm-role=worker`, any region) — added with `ops/fleet/`

The fleet's workers are spot instances in several regions with new instance
ids every time the hunter launches one, so naming ARNs would not work. The
policy therefore grants `rs` the same two actions on **any instance in the
account tagged `glm-role=worker`**: `ssm:StartSession` conditioned on
`ssm:resourceTag/glm-role`, and `SendSSHPublicKey` conditioned on
`ec2:ResourceTag/glm-role` plus the same `ec2:osuser = ubuntu` pin. Only
`ops/fleet/terraform/` launch templates apply that tag, and only the
`glm-fleet-hunter` role may launch with it (its `RunInstances` grant requires
`aws:RequestTag/glm-role = worker`), so the set of boxes this reaches is exactly
the fleet.

Two things that look redundant and are not:

* `AWS-StartSSHSession` is in its **own** statement
  (`ReservedSshDocumentAnyRegion`, all regions). A condition applies to every
  resource of its statement, and the document carries no `glm-role` tag, so
  putting the document ARN next to the tag-conditioned instance ARN would
  evaluate to *false* for the document and deny the whole session.
* The original Tokyo statements stay: the hub is not tagged `glm-role=worker`
  (it is the hunter, not a worker), so the tag grant does not cover it.

Client side: `ssm-ssh-proxy` takes the region from `AWS_REGION` in the
`ProxyCommand`, so a worker's `Host llm-w-<id>.rs` entry needs the **worker's**
region there, not `ap-northeast-1`. Same `put-role-policy` command below applies
the new file.

## Apply — `rs` shell

```bash
cd ops/iam
aws iam put-role-policy \
  --role-name vd-reserved-rolesanywhere-ssh \
  --policy-name llm-box-tokyo-ssh \
  --policy-document file://rs-reserved-ssh-llm-box.json
```

## Apply — team port-forward

The role and its policy already exist. The unfinished step is the profile's
attribute mappings — see `access/ADMIN-RUNBOOK.md` step 3, or just:

```bash
cd ../../access && ./fix-attribute-mappings.sh
```

Then distribute the `[profile llm]` block (ADMIN-RUNBOOK step 4). Engineers keep
their existing certificate — the trust policy accepts
`OU=vd-dataplatform-ssh-access` — so nothing is re-issued.

## Verify

```bash
# rs gets a shell
ssh llm.rs 'whoami'                       # -> ubuntu

# a teammate gets a tunnel and NOT a shell
cd ../../access && ./verify-llm-access.sh llm
```

`verify-llm-access.sh` checks the allowed path works and that
`AWS-StartSSHSession`, both `StartPortForwardingSession*` variants,
`SSM-SessionManagerRunShell`, the no-document default, `SendSSHPublicKey` and
`ssm:SendCommand` are all denied.

Also re-check that `dp` still reaches Singapore (`ssh gpu1.dp true`) after any
change to these roles — that is the regression this split is shaped to avoid.

## `rs-reserved-rolesanywhere-sshPolicy.json` — the base `Owner=reserved` grant, any region

The role's original inline policy (`vd-reserved-rolesanywhere-sshPolicy`) pinned
the instance and document ARNs to `ap-southeast-1`. That is why Tokyo needed
`rs-reserved-ssh-llm-box.json` on 2026-09-10, and why the us-west-1 spot canary
was denied `SendSSHPublicKey` on 2026-09-12. The boundary is the tag, not the
region; this file is the same policy with `*` for the region in those three
places. Apply:

```bash
cd ops/iam
aws iam put-role-policy \
  --role-name vd-reserved-rolesanywhere-ssh \
  --policy-name vd-reserved-rolesanywhere-sshPolicy \
  --policy-document file://rs-reserved-rolesanywhere-sshPolicy.json
```
With this in place the tag-based worker statements in `rs-reserved-ssh-llm-box.json`
are redundant (workers carry `Owner=reserved` too) but harmless.
