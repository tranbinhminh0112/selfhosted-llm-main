# Admin runbook — SSM tunnel access to the self-hosted LLM endpoint

Run these **as an admin** (needs `iam:*`, `rolesanywhere:*`, `ssm:CreateDocument`).
The Roles Anywhere role used for SSH cannot do any of it.

**Decision taken 2026-09-10:** the team reuses the certificates it already holds
(`OU=vd-dataplatform-ssh-access`) rather than being issued LLM-only certs. The
CA private key was not available and re-issuing to ~20 engineers was not worth
it. Read the next section before you run anything — it changes what this
deployment is for.

---

## What this gives you

**Attribution.** Every tunnel appears in CloudTrail as `ssm:StartSession` with
the target instance, the document name, `sourceIdentity` = the certificate's
Subject CN, and a session name = the certificate's hex serial. Per-person,
un-spoofable, in-account. This was the reason for choosing SSM over a public
reverse proxy.

**A real port-forward-only boundary — as of 2026-09-10.** Verified end to end
with a live team certificate: 8/8 checks pass. The tunnel works; and
`AWS-StartSSHSession`, both `StartPortForwardingSession*` variants,
`SSM-SessionManagerRunShell`, `start-session` with no document at all,
`SendSSHPublicKey` and `ssm:SendCommand` are every one denied.

This is worth reading carefully, because the boundary rests on **two**
independent things and an earlier version of this runbook said it did not exist:

1. **The role.** `vd-llm-user-rolesanywhere` is scoped to one instance, one
   document, one port, and explicitly denies the shell and command paths.
2. **The tag.** The certificate that assumes the LLM role is the same one that
   assumes `vd-dataprocessing-rolesanywhere-ssh`, so on its own the role would be
   a safe default rather than an enforcement point — there is no trust-policy
   condition key for the profile ARN (`aws:SourceArn` is the *trust anchor*), and
   the role ARN is a line in each engineer's own `~/.aws/config`. What closes it
   is that the box is tagged `Owner=reserved`: the dp/dm/be roles scope
   `StartSession` by that tag, so they now have **no access to this box at all**.
   Tested — all three return `AccessDenied`.

**So the boundary is a property of the tag as much as of the role.** If
`Owner` is ever changed back, dp/dm/be regain shell here and the boundary
silently reverts to cosmetic, with nothing failing to announce it. Re-run
`./verify-llm-access.sh llm` after any change to that tag or to those roles.

---

## 1. Create the SSM document

```bash
cd ~/workspace/vd-selfhosted-llm/access
aws ssm create-document \
  --region ap-northeast-1 \
  --name vd-llm-portforward-8000 \
  --document-type Session \
  --document-format YAML \
  --content file://ssm-doc-vd-llm-portforward-8000.yaml
```

Two things in that file must not be "tidied" — both are commented in place:

* **No `host` key.** The agent then hard-codes loopback, so the destination
  cannot be supplied by the caller. Writing `host: 127.0.0.1` explicitly is worse
  than useless: from agent 3.3.5068.0 it is *rejected* as a denied address class,
  and the agent auto-updates, so it would work today and fail later looking like
  a model outage.
* **`portNumber: '8000'` is a quoted literal** with no `{{ }}` placeholder, so no
  client input can reach it. Unquoted it fails to unmarshal.

---

## 2. Consider one policy edit before creating the role

`iam-policy-llm-tunnel-v2.json` grants `ssm:TerminateSession` **and
`ssm:ResumeSession` on `Resource: "*"`**. AWS's own sample policy scopes both to
sessions the caller started.

* `TerminateSession` on `*` — a nuisance; an engineer could kill your session.
* `ResumeSession` on `*` — the API for attaching to an *existing* session.

Not verified whether SSM permits resuming another principal's session, so treat
it as an unclosed gap rather than a known hole. Cheapest safe fix: delete
`"ssm:ResumeSession"` from the `ReconnectAndCloseSessions` statement. The cost is
auto-reconnect after a network blip, and `sh-tunnel-ensure` reopens the tunnel
anyway. Scoping by session ARN is the textbook fix, but the `${aws:userid}`
pattern needs testing under Roles Anywhere first — the session name there is the
certificate serial, not the userid.

Note also: the comment in `setup-rolesanywhere-llm.sh` about
`--accept-role-session-name` claims the policy has session-scoped grants on
`session/${aws:userid}-*`. It does not — they are `*`. The argument for omitting
that flag still stands on CloudTrail attribution grounds.

---

## 3. Create the role, policy and profile

```bash
./setup-rolesanywhere-llm.sh
```

Creates role `vd-llm-user-rolesanywhere`, attaches `iam-policy-llm-tunnel-v2.json`,
creates profile `vd-llm-user`. **Note the profile ARN it prints** — engineers
need it.

The trust policy accepts `OU` in
`{vd-dataplatform-ssh-access, vd-dataplatform-llm-user}`. The first is what the
team already has; the second is kept so LLM-only certs work unchanged if the CA
key ever resurfaces.

After creating the profile it makes two `put-attribute-mapping` calls. **These
are not optional, and they are not part of `create-profile`** — that call has no
`--attribute-mappings` parameter; the field appears only in its response.
Mapping is per-profile, and an unmapped field means the principal tag is absent,
where `StringEquals` evaluates *false* — the role and profile would both be
created successfully and then be unassumable by everyone, with nothing in the
error pointing at the cause.

If the script dies between the two, re-run just the mapping calls with the
`profileId` it printed; do not re-run the whole script.

---

## 4. Give each engineer their `[profile llm]`

Same certificate and key they already use for `[profile dp]` / `dm` / `be` /
`rs` — only the profile
and role ARNs differ.

```ini
[profile llm]
region = ap-northeast-1
credential_process = /usr/local/bin/aws_signing_helper credential-process --certificate /home/<user>/.aws/ra/<user>.pem --private-key /home/<user>/.aws/ra/<user>.key --trust-anchor-arn arn:aws:rolesanywhere:ap-southeast-1:732453274469:trust-anchor/39b79052-e90f-4762-aade-952a1a2c065b --profile-arn arn:aws:rolesanywhere:ap-southeast-1:732453274469:profile/ecc17732-9b74-4d1a-ae4d-0d2edd51697b --role-arn arn:aws:iam::732453274469:role/vd-llm-user-rolesanywhere
```

> ⚠️ **`credential_process` must be on ONE line.** Do not wrap it with `\`
> continuations. The AWS config parser does not treat a trailing backslash as a
> line continuation — it keeps the `\` and the newlines as part of the value,
> and splits the command itself rather than passing it to a shell. The
> certificate argument then never receives a clean path and
> `aws_signing_helper` falls back to cert-store handling, failing with
> `unable to use cert store signer on linux`. Your existing `[profile dp]` is a
> single line for the same reason.


The wrappers pick this up automatically — `sh-tunnel-ensure` tries SSM with
profile `llm`. There is no fallback path any more.

---

## 5. Verify

```bash
./verify-llm-access.sh llm       # run with a TEAMMATE's cert, not yours
```

Checks the allowed path works and that `AWS-StartSSHSession`,
`AWS-StartPortForwardingSession*`, `SSM-SessionManagerRunShell`,
`SendSSHPublicKey` and `ssm:SendCommand` are all denied **to this role**. Those
denials come from the `NotResource` statement rather than by name, so grepping
the policy for `StartSSHSession` finds nothing — that is expected.

The check the script cannot do, and the one that matters most:

**Confirm the audit trail is real.** After a session, find the CloudTrail
`StartSession` event and confirm `sourceIdentity` = that engineer's cert CN and
the document name is `vd-llm-portforward-8000`. Attribution is the entire
justification for this deployment, so prove it rather than assume it.

Do **not** bother testing whether the cert can reach the SSH role. It can, by
design of the decision above. That test only makes sense under the LLM-only-cert
model.

---

## Rollback

Delete profile, role and document. **There is no fallback** — that removes team
access entirely until it is recreated, because the `llmfwd` SSH path was retired
on 2026-09-10 (account locked, `authorized_keys` disabled) and `dp`/`dm`/`be`
have no grant on this box. Re-run `setup-rolesanywhere-llm.sh` plus
`fix-attribute-mappings.sh` to restore. Nothing on the box itself changes.

---

## Restoring the boundary

Two options, if port-forward-only ever has to be genuinely enforced:

1. **Tighten the SSH role instead of the LLM role** — no new certs needed. Add a
   CN allowlist to `vd-dataprocessing-rolesanywhere-ssh`'s trust policy so only
   admins can assume it, while the LLM role keeps accepting the whole
   `vd-dataplatform-ssh-access` OU. Existing certs then forward but do not shell.
   **Check the blast radius first**: that role's name suggests non-LLM consumers,
   and tightening it affects all of them, not just this project.

2. **Issue LLM-only certs** — `unused/new-llm-cert.sh` and
   `unused/sign-llm-cert.sh` are complete and tested; the signer refuses any CSR
   without `OU=vd-dataplatform-llm-user`. Needs the CA private key. The trust
   policy already accepts that OU, so nothing else changes.

## What this does and does not attribute

CloudTrail attributes **tunnel establishment** — who opened a tunnel, when, with
which certificate. It does not see individual model requests. Per-request
attribution lives in LiteLLM's spend logs (per-key, per-user, token counts,
cost). You need both to answer "who used how much".

## Spot fleet (2026-09-12)

The Tokyo box is the **hub**: ingress (SSM → nginx :8000 → LiteLLM), keys,
metrics, and one on-demand engine. Extra GPU capacity comes from **spot
workers** in whatever region/AZ has capacity, found and managed by
`spot-hunter` on the hub. Nothing changes for engineers: same tunnel,
same endpoint, same keys.

| piece | where | what |
|---|---|---|
| `ops/fleet/terraform/` | owner applies | per-region worker VPC (`10.<n>.0.0/16`), SG (8001 from the hub VPC only), launch templates per profile, VPC peering to Tokyo, IAM roles `glm-worker` / `glm-fleet-hunter` |
| `ops/fleet/worker/` | shipped to S3 as a tarball, run by user-data | `bootstrap.sh` (ECR pull, checkpoint from S3 to NVMe, units/patches, mooncake, drain-aware nginx on `<private-ip>:8001`, spot watcher), profiles `sm120-nvfp4-tp4` (g7e) and `hopper-fp8-tp8` (p5) |
| `ops/fleet/spot-hunter/` | systemd on the hub | every 5 min: inventory workers by tag, register/deregister them in LiteLLM (`/model/new`, `/model/delete`), rank (region, AZ, type) by placement score and price, launch within `budget_usd_per_hour` / `max_workers`, write Prometheus targets |
| `ops/box/litellm/litellm-config.yaml` | hub | `router_settings` (simple-shuffle + per-key affinity, cooldown policy), `store_model_in_db` |
| `ops/box/docker-compose.yml` | hub | `tcp_syn_retries=2` on the LiteLLM container — without it a stopped worker stalls a request ~270 s |

Day-to-day:
- **Pause the fleet**: `budget_usd_per_hour: 0` in `/opt/llmstack/fleet.yaml`
  (no new launches; running workers stay until interrupted) or
  `max_workers: 0` + stop the instances. `systemctl restart spot-hunter`.
- **Drain one worker by hand** (maintenance): on it, `touch /run/llm/drain`
  → its nginx answers 503, LiteLLM cools it within one request and routes
  elsewhere; in-flight streams finish. `rm` the file to undrain.
- **Admin SSH to a worker**: SSM, same as the hub — the `rs` policy allows
  any instance tagged `glm-role=worker`; add a `Host llm-w-<id>.rs` entry
  with the instance id.
- **Ship a stack change** (unit, patch, script): `make -C ops/fleet
  stack-tarball stack-upload BUCKET=vd-glm-artifacts`, then stop/start the
  workers (bootstrap re-runs on every boot).
- **Watch it**: Grafana `box` variable (primary + each worker), "Fleet
  workers", "Fleet spend vs budget", "Requests/s by deployment", "Spot
  candidates". `journalctl -u spot-hunter -f`.

## Scheduled stop/start of the GPU worker

Weekday hours only: the worker costs $23.29/h on spot, so 24/7 is ~$16,769/mo
against ~$5,252/mo for 08:45-19:00 Mon-Fri (ICT) -- about $11,500/mo saved.
Start is 08:45, not 09:00, because a STOP WIPES THE INSTANCE STORE: the 476 GB
checkpoint re-downloads from HuggingFace (~2 min) and the engine loads (~6.5 min),
so the box needs ~15 min to be *serving* rather than *starting*.

Two halves, and both have to work:

**Box side -- `restore-engine.service` (installed, enabled).** Nothing else brings
the engine back. /opt/dlami/nvme is instance store and /run is tmpfs, so a stop
wipes both the checkpoint AND the readiness marker the vLLM unit gates on
(`ConditionPathExists`), and this box's user-data is empty so the fleet bootstrap
never re-runs. Without this unit the box returns with a healthy nginx, no engine,
and 502s until someone SSHes in. Test it with `restore-engine.sh --check`, which
verifies and never starts anything -- running the plain script on a box whose
engine is ALREADY UP makes the new unit fight the live container for :8001 and
the GPUs.

**AWS side -- EventBridge Scheduler.** Times carry an explicit
`--schedule-expression-timezone Asia/Ho_Chi_Minh`; without it cron is read as UTC
and fires 7 hours off.

### It failed silently the first night. Check these before trusting it.

The first scheduled stop (2026-09-16 19:00 ICT) did not happen and left no trace
anywhere: correct cron, correct timezone, ENABLED, role trusted -- the box simply
ran all night (~$303). Cause: the IAM policy's Resource was
`arn:aws:ec2:::instance/` -- an unquoted heredoc whose `${REGION}/${ACCT}/${INST}`
never expanded. The schedule fired, assumed the role, got AccessDenied on an ARN
matching nothing, retried, and dropped the event. No DLQ, so no evidence.

Verify BOTH of the places that same mistake can hide:
```bash
# the policy must name the full ARN, not arn:aws:ec2:::instance/
aws iam get-role-policy --role-name vd-p5-scheduler --policy-name start-stop-p5 \
  --query 'PolicyDocument.Statement[0].Resource' --output text

# and the target Input must carry a real instance id, not an empty one
aws --region us-west-1 scheduler get-schedule --name p5-stop --query 'Target' --output json
```
Then prove it without waiting for the window:
```bash
aws iam simulate-principal-policy \
  --policy-source-arn arn:aws:iam::732453274469:role/vd-p5-scheduler \
  --action-names ec2:StopInstances ec2:StartInstances \
  --resource-arns arn:aws:ec2:us-west-1:732453274469:instance/i-001b8f861b5eb67a7 \
  --query 'EvaluationResults[].[EvalActionName,EvalDecision]' --output table
```
Both must read `allowed`.

**Write IAM and target JSON with a QUOTED heredoc and literal values.** Never
`${VAR}` inside a policy or a `--target` payload: a wrong-but-valid document is
accepted by AWS and fails only at invocation time, silently.

**Add a DLQ** to both schedules with an alarm on it. This failure was invisible
for 19 hours and was only found because someone asked. A DLQ turns a missed stop
into a message instead of a night of compute.

**The capacity risk is now routine, not rare.** A stopped spot instance reserves
nothing, so every weekday 08:45 start re-enters the capacity race -- and
us-west-1c's placement score moved 9 -> 3 in seven hours on 2026-09-12. With no
second worker and no LiteLLM fallback, a failed morning start is a dead endpoint
for the whole team at 09:00. Alarm on the START failing, not just on the schedule
firing.

## A unit that "started" but did not run

`systemctl start` **exits 0 when a ConditionPathExists fails.** The unit is
skipped, nothing runs, and every caller sees success. This is the single most
dangerous fact about the worker units, because the engine is gated on exactly
such a condition.

Found 2026-09-17, the evening before the first scheduled 08:45 start would have
used it. The p5 has BOTH worker units installed:

    vllm-glm-worker@.service   gate /run/glm/checkpoint-%i.ready   <- in production
    vllm-worker@.service       gate /run/llm/checkpoint-%i.ready   <- the repo rename

`restore-engine.sh` touched the **/run/glm** marker and then started
**vllm-worker@**, which gates on **/run/llm** -- a directory that does not exist.
So the scheduled start would have downloaded the checkpoint, reported success,
and left the box with a healthy nginx and no engine: 502s at 09:00 with a green
oneshot and nothing in the logs saying why.

`restore-engine.sh` now picks whichever unit is installed (preferring the one in
production) and reads the gate out of **that unit's own file**, so the two cannot
disagree again. It then verifies: unit active, then `/health` 200 within 15
minutes, exiting non-zero otherwise. A failed unit is alarmable; a green one that
did nothing is not.

Check it any time -- safe against a running engine, `systemctl start` on an
active unit is a no-op:

    ssh p5.rs 'sudo /usr/local/bin/restore-engine.sh'          # full path, exits in ~5 s
    ssh p5.rs 'sudo /usr/local/bin/restore-engine.sh --check'  # never starts anything

Both units still exist. Starting `vllm-worker@` by hand would try to run a second
container (`vllm_engine`) against the same GPUs and port 8001; the port bind
fails first, so it errors rather than corrupting anything. Delete it once the
rename actually happens.

## "No deployments available" while the engine is healthy

The router has cooled the only deployment. Symptom, seen by every client at once:

    No deployments available for selected model, Try again in 300 seconds.
    Passed model=deepseek-v41-flash. cooldown_list=['ds-p5-usw1']

**Check the engine first, not the proxy** -- it is usually already fine:

    ssh p5.rs 'curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:8001/health'

If that is 200, the cooldown is stale and the fix is to restart the proxy, which
clears the router's in-memory cooldown state:

    ssh llm.rs 'sudo docker restart llmstack_litellm'   # ~20 s

If it is 000 the engine is still loading (~6 min from a restart) -- wait, do not
restart anything, and do not retry in a loop, which only re-arms the cooldown.

How a stale cooldown happens: a 502 from the worker nginx (engine down, nginx up)
cools the deployment, and `allowed_fails_policy` cools it on the FIRST 502. Every
request during the engine's ~6 min weight load re-arms the timer, so with the
fleet's 300 s setting the proxy stays dark for minutes after the engine recovers.
`cooldown_time` is 10 s while this is the only worker for exactly that reason.

To find out why the engine went down in the first place, see "the engine exited 0
and it was still a crash" below.

## The engine exited 0 and it was still a crash

vLLM shuts down gracefully when its engine core dies, so a crash leaves
`ExitCode=0`, `OOMKilled=false` and a tidy "Shutting down / Application shutdown
complete" in the log. Never conclude "clean stop" from the exit code.

    # the unit is vllm-glm-worker@, NOT vllm-worker@ (the repo rename has not shipped)
    ssh p5.rs 'sudo journalctl -u "vllm-glm-worker@hopper-deepseek-v41-tp8.service" \
                 --since "30 min ago" | grep -A40 "EngineCore encountered a fatal error"'

The real cause is in the EngineCore traceback, which appears BEFORE the API
server's `EngineDeadError`. A `Control process exited, status=1/FAILURE` line on
the unit is ExecStop reacting to an already-dead container, not the cause.

Known cause, 2026-09-17: a Mooncake store-connector assertion
(`Missing current block table for store request ...`), once in ~20 h. systemd
restarts the engine automatically -- `Restart=always`, `RestartSec=30`, but
`StartLimitBurst=10` per hour, so a flapping engine will eventually stay down and
need `systemctl reset-failed`.

## reasoning_effort: the levels, and the proxy hook that guards them

DeepSeek-V4.1-Flash accepts exactly `none`, `low` (25), `high` (50, the default),
`xhigh` (75), `max` (100), **or an integer 1-100** passed in `chat_template_kwargs`
(the top-level OpenAI field is a `Literal` and 422s on an int). Anything else is a
400 from the engine before any inference:

    DeepSeek V4.1 reasoning_effort must be low, high, xhigh, max,
    or an integer within [1, 100] in chat_template_kwargs

**Codex CLI and Cursor both default to `medium`**, which is not in that set. That
is a default-configuration failure, not an exotic one: four hit production on
2026-09-17. `ops/box/litellm/clamp_reasoning_effort.py` is a LiteLLM pre-call hook
that translates to the nearest valid level, ties upward — `minimal`->`low`,
`medium`->`high` (so `medium` behaves exactly like sending nothing). Unknown
strings are deliberately NOT rewritten: they still 400, because silently
normalising junk is how GLM-5.3's `max` default hid for a week.

Mounted read-only into the container and registered in `litellm_settings.callbacks`.
Changing it needs `docker compose up -d litellm` (a recreate — the mount list
changes), which is ~15 s where the proxy answers nothing. Check the engine is idle
first: `curl -s http://172.31.3.254:8001/metrics | grep num_requests_running`.

Verify after a change, from inside the container so the master key is never printed:

    docker cp probe_effort.py llmstack_litellm:/tmp/ && \
      docker exec llmstack_litellm python3 /tmp/probe_effort.py

`medium` and `minimal` must return 200 (translated), `low`/`high`/`xhigh`/`max`
must return 200 untouched, and a nonsense value must still return 400.

To see whether clients are actually sending invalid values:

    docker logs --since 24h llmstack_litellm 2>&1 | grep clamp_reasoning_effort

Each line ends in `xN`: the count for that (value, call type) since the container
started. Only the first occurrence and every hundredth after it are printed -- a
misconfigured client sends the same value on every request, so printing each one
would bury the rest of the log. **An empty result means no client sent an invalid
value**, not that the hook is broken.

Both hooks install their OWN stderr handler. LiteLLM's container runs the root
logger at WARNING with no handlers, so a plain `logging.getLogger(...).info(...)`
goes nowhere -- `strip_server_tools` had logged nothing at all in its entire life
on the box before this was found (2026-09-17). If you write a third hook, copy the
handler block or it will be silent too.

Cost of a level, measured 2026-09-17 (3 reps; DSpark's probabilistic drafting means
temp 0 is NOT reproducible, so single samples cannot separate adjacent levels):
`none` 533 output tokens / 1.8 s, `low` 1,054 / 3.8 s, `high` 1,276 / 4.5 s,
`xhigh` 4,010 / 13.9 s, `max` 4,180 / 13.9 s. The cliff is `high`->`xhigh` at 3.1x;
`max` adds nothing over `xhigh`. Raising the server default is therefore a
concurrency decision, not a quality one — output tokens are what runs out first.

**/v1/messages is not affected.** LiteLLM's `hosted_vllm` chat transformation
buckets Anthropic `thinking.budget_tokens` into an effort and two of its four
buckets (`medium`, `minimal`) are invalid — but `/v1/messages` routes natively to
vLLM's own Anthropic endpoint, so the bucketing never runs. Verified by probe, not
by reading: budgets 1024/4000/10000 and `type=adaptive` all return 200.

## Changing the served model — the complete checklist

Learned the hard way on 2026-09-16: the GLM→DeepSeek cutover changed the model in
three places and missed the fourth, so every team key 403'd on first use with
`key not allowed to access model`. All five steps, in order:

1. **`litellm-config.yaml`** — add the new model group, remove the old one.
   REMOVE rather than leave pointing at a dead engine: an absent group returns
   `400 Invalid model name`, a dead one returns 500s that read as an outage.
2. **`/opt/llmstack/model_prices.json`** — add BOTH `<model>` and
   `hosted_vllm/<model>`. LiteLLM prices from this catalogue on different code
   paths and a miss records **$0 spend silently**. Not tracked in this repo.
3. **Key / team model allowlists** — the one that bites.
   ```bash
   # who is restricted to what
   docker exec llmstack_litellm_db psql -U litellm -d litellm -t -A -F'|' -c \
     "select coalesce(key_alias,user_id), models from \"LiteLLM_VerificationToken\";"
   docker exec llmstack_litellm_db psql -U litellm -d litellm -t -A -F'|' -c \
     "select team_alias, models from \"LiteLLM_TeamTable\";"
   ```
   Keys showing `{all-team-models}` inherit from the team, so updating the TEAM
   fixes all of them at once. Keys with an explicit list need updating one by one
   — prefer setting them to `all-team-models` so the next swap is a single change.
   Use the API (`/team/update`, `/key/update`), not raw SQL: LiteLLM caches key
   metadata in memory and a direct DB write will not take effect until a restart.
   `/key/update` accepts the HASHED token from the `token` column.
4. **Restart LiteLLM** — `docker restart llmstack_litellm`. `docker compose up -d`
   does NOT reload a bind-mounted config; it only recreates on a service-definition
   change, and the config is read at startup.
5. **`prometheus.yml`** — repoint the `vllm` job, or every Grafana panel is blank.

Verify with a REAL virtual key through the tunnel, not the master key — the master
key bypasses the allowlist and will pass while every team key fails:
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:19443/v1/messages \
  -H "content-type: application/json" -H "x-api-key: $(cat ~/.config/vd-llm/api-key)" \
  -H 'anthropic-version: 2023-06-01' \
  -d '{"model":"<new-model>","max_tokens":400,"messages":[{"role":"user","content":"ping"}]}'
```
A `403 key not allowed to access model` means step 3 was missed.

Note `$$` is the shell's PID: never dollar-quote psql strings inside a
double-quoted ssh command. Use a script file.

## DeepSeek-V4.1-Flash canary (`ops/claude-deepseek`)

`ops/claude-deepseek` runs Claude Code against the DeepSeek-V4.1-Flash engine on
the us-west-1 spot box. **Admin/evaluation only** -- it hits raw vLLM with no
LiteLLM in front, so no key, no per-person attribution, no spend log, and none
of the redaction the metrics-only policy relies on (nothing records prompt
content either -- vLLM does not log bodies -- but nothing accounts for it).
Never hand it to the team; `access/claude-sh` is the team path.

It opens its own SSM tunnel (`AWS-StartPortForwardingSessionToRemoteHost`, the
document the `rs` policy allows) on local port 19445, and reads the model id and
context length from `/v1/models` so a relaunched canary needs no edit. If the
box is stopped it says so and prints the `start-instances` command; a start
costs ~12 min (instance store is wiped, so the 476 GB checkpoint re-downloads).

Measured on 8x H100, fp8 KV + DSpark-5: 0.23-0.26 s short completions, 204-513
tok/s decode, 5.32M-token KV pool, 262K-token prompts clean. Findings:
`ops/fleet/worker/HOPPER-CANARY.md`.

What the fleet does NOT do: make ingress redundant. If the hub is down, the
endpoint is down, workers or not.
