# Self-hosted coding model (team onboarding)

> **Paste-into-Confluence source.** This file is the canonical text; the
> Confluence page should link back here so the two do not drift.
> Repo: https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm

---

## What this is

A self-hosted **DeepSeek-V4.1-Flash**, served since 2026-09-16. (GLM-5.3-Flash ran
here until then and was retired when the Tokyo box lost its GPU.) It runs on
**8x H100 (p5.48xlarge) in us-west-1**; the Tokyo box you tunnel to is the
gateway that holds your key, the routing and the usage log, and has no GPU of its
own. You do not need to care which region the GPU is in — the endpoint, port and
key are unchanged. It speaks three wire protocols, so it works with
**Claude Code, Codex, Cursor and pi** — no code changes, just a wrapper script.

| | |
|---|---|
| Model | `deepseek-v41-flash` |
| Context window | **524,288 tokens (512K)** |
| Concurrency | **32 sequences per box**; extra spot boxes join automatically when capacity is available (one endpoint, same keys) |
| Cost | Billed to the box, not per-seat. Usage is tracked per person. |
| Endpoint | `http://localhost:19443` once your tunnel is up |

> ⚠️ **32 concurrent sequences is the whole team's budget.** Agentic tools fan
> out aggressively, so two or three people running long sessions will queue each
> other. Say something in the channel before a long run.

---

## Before you start — ask @haipvh for two things

1. **Your API key** (starts `sk-`). Per person, so usage and cost are attributed
   to you.
2. **The `[profile llm]` block** to paste into `~/.aws/config` (below).

**No new certificate.** It reuses the Roles Anywhere cert you already have behind
`[profile dp]` / `dm` / `be` — same `.pem`, same `.key`, just a different role.
Nothing is re-issued and your private key never moves.

You also need these already working — if you use the data platform boxes, you
have them:

- `aws` CLI and `session-manager-plugin`
- `aws_signing_helper` (you have it if any of your existing profiles work)

---

## Setup (once, ~5 minutes)

### 1. Save your API key

```bash
mkdir -p ~/.config/vd-llm && chmod 700 ~/.config/vd-llm
printf 'sk-YOUR-KEY-HERE\n' > ~/.config/vd-llm/api-key
chmod 600 ~/.config/vd-llm/api-key
```

### 2. Copy the scripts into `~/bin`

From the repo, into `~/bin/`, then `chmod +x`:

| File | Purpose |
|---|---|
| [`sh-tunnel-ensure`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/sh-tunnel-ensure) | Opens/reuses the tunnel. Sourced by the others. |
| [`claude-sh`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/claude-sh) | Claude Code |
| [`codex-sh`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/codex-sh) | Codex |
| [`cursor-sh`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/cursor-sh) | Cursor |
| [`pi-sh`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/pi-sh) | pi |
| [`deepseek-agent`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/deepseek-agent) | Optional. Delegate one job to the box from a session running on Anthropic models. |
| [`swe-worker`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/swe-worker) | Optional. `deepseek-agent` with a file allowlist, a verify command and a fixed report. |

### 3. Add `[profile llm]` to `~/.aws/config`

Paste this, replacing `<user>` with your username. The certificate paths are the
ones you already use — do not generate new ones.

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


Check it: `aws --profile llm sts get-caller-identity` should return an ARN ending
`vd-llm-user-rolesanywhere/<your cert serial>`.

> ❗ **Region.** `ap-northeast-1` is not a typo. This box is in **Tokyo** while
> the rest of the fleet is in Singapore. Omit it and you get
> `InvalidInstanceID.NotFound`, which reads like a wrong instance ID.

> 🔒 **`llm` is a separate role from `dp`/`dm`/`be` on purpose.** It can do
> exactly one thing — forward `127.0.0.1:8000` on this one box — and explicitly
> denies `SendCommand`, `SendSSHPublicKey` and every other session document. Your
> normal profiles are unchanged and have no access here at all.

### 4. Run it

```bash
claude-sh
```

That is the whole thing. The wrapper opens the tunnel itself on local port
**19443**, waits for it, and starts the tool. Run it again later and it reuses
the tunnel.

---

## Per-tool notes

### Claude Code — `claude-sh`

Inside a session, `/context` should show **524,288**. If it shows 200,000, the
`CLAUDE_CODE_MAX_CONTEXT_TOKENS` export is not reaching the process.

> 🚫 **Do NOT put `ANTHROPIC_BASE_URL` in `~/.claude/settings.json`.** That file
> applies to *every* Claude Code session, so it will redirect your normal
> Anthropic work at this box and 401 everything until you find and remove it.
> This has actually happened. The wrapper scopes the override to one process.

**You cannot mix the self-hosted model and Anthropic models in one Claude Code session.** Claude
Code hides the built-in Anthropic models whenever the base URL points elsewhere.
Use `claude` for Anthropic and `claude-sh` for the box — two separate
processes.

### Codex — `codex-sh`, or a profile

Codex *can* hold both. Keep your OpenAI defaults in `~/.codex/config.toml`, add
the provider block, and put the self-hosted overrides in `~/.codex/selfhosted.config.toml`:

```toml
# ~/.codex/config.toml
[model_providers.selfhosted]
name = "DeepSeek-V4.1-Flash (self-hosted)"
base_url = "http://localhost:19443/v1"
env_key = "SH_API_KEY"
```

```toml
# ~/.codex/selfhosted.config.toml
model = "deepseek-v41-flash"
model_provider = "selfhosted"
```

Then `codex` is OpenAI as before, and `codex -p sh` is the box. Note this must
be `~/.codex/config.toml` — a project-level file ignores `model_providers`.

A harmless warning appears on every run: `Model metadata for deepseek-v41-flash not
found`. Known, cosmetic.

### Cursor — `cursor-sh`

Cursor stores model config in an encrypted local DB, so it cannot be scripted.
Run `cursor-sh`; it opens the tunnel and prints the two values to paste into
**Settings → Models → OpenAI API** (base URL `http://localhost:19443/v1` plus
your key). Add `deepseek-v41-flash` as a custom model name. Leave the tunnel running.

### pi — `pi-sh`

Writes `~/.pi/agent/models.json` for you. If you hand-edit it, two fields matter:
`contextWindow: 524288` (pi defaults to 128000 and will truncate silently) and
`compat.supportsDeveloperRole: false`.

---

## What to expect

- **First token is slow on long prompts; generation is fast.** Measured on an
  idle box: a short reply in ~0.25s, ~8s before the first token on a 100K-token
  context, ~40s at 480K. Generation runs around 140 tokens/s. Under real load,
  add queue time to all of these — they are floors, not p95s.
- **Staying in one session beats restarting.** Repeated context is served from
  cache (a GPU pool plus a 1.2 TB host-RAM tier on the worker). Restarting throws
  that away and pays full prefill again.
- **It is a reasoning model**, so expect a thinking block before the answer. On
  raw API calls, set a generous `max_tokens`: a small budget can be consumed
  entirely by reasoning and return empty content. (64 is too small; 400+ is fine.)
- **`reasoning_effort` controls how hard it thinks.** Valid values: `none`, `low`,
  `high` (default), `xhigh`, `max` — or an integer 1–100 passed in
  `chat_template_kwargs`. Measured on a debugging prompt: `none` ~530 output
  tokens in 1.8s, `high` ~1,280 in 4.5s, `xhigh` ~4,000 in 14s. `max` is barely
  different from `xhigh`. Clients that default to `medium` or `minimal` (Codex,
  Cursor) are translated at the proxy, so they just work.
- **Images are not supported.** The engine is started `--language-model-only`,
  which is what makes a 476 GB multimodal checkpoint fit across 8 GPUs. A pasted
  screenshot returns `At most 0 image(s) may be provided in one prompt`.
- **After a worker restart the model takes ~6 minutes to load**, ~8 if its local
  copy of the weights was wiped. `500 Cannot connect to host` during that window
  is expected — wait, do not retry in a loop.
- ⚠️ **The GPU worker is a spot instance** and AWS can reclaim it. Requests fail
  rather than hang; ping the channel if it happens.

---

## Privacy — what is and is not recorded

Your prompts are your source code. The observability stack is **metrics only**.

**Recorded:** request counts, tokens in/out, cost, latency, cache hit rates,
your key identity.

**Not recorded:** prompts, completions, reasoning traces, tool arguments, file
contents. Content fields are replaced with the literal `redacted-by-litellm`
before anything is stored, and this was verified with a 50-request canary.

Full policy: [`OBSERVABILITY-POLICY.md`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/OBSERVABILITY-POLICY.md)

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `401` | Missing or wrong API key |
| `401` on your *normal* Claude too | You have an `env` block in `~/.claude/settings.json` — remove it |
| `InvalidInstanceID.NotFound` | Missing `AWS_REGION=ap-northeast-1` |
| `AccessDenied` on `StartSession` | You used a document other than `vd-llm-portforward-8000`. Only that one is granted, by design |
| `TargetNotConnected` | The box is stopped, or its SSM agent is down |
| Tunnel will not start | `aws --profile llm sts get-caller-identity` — expired cert, or `[profile llm]` missing/mistyped |
| `500 Cannot connect to host` | Box restarted; model still loading (~10 min) |
| `400 ... tools.0.input_schema Field required` (`web_search_20250305`) | Claude Code offered Anthropic's hosted WebSearch tool; the box has no such tool. Fixed 2026-09-11 in the proxy and in `claude-sh` (`--disallowedTools WebSearch,WebFetch`) — update your copy of the wrapper |
| `/context` shows 200,000 | `CLAUDE_CODE_MAX_CONTEXT_TOKENS` not reaching the process |
| Everything is slow | Check the channel — someone may be running a wide agentic job; the box count follows spot capacity, check Grafana "Fleet workers" |

---

## Security model, briefly

Your profile is granted `ssm:StartSession` on this box for exactly one document,
`vd-llm-portforward-8000`, and that document hard-codes its destination to
`127.0.0.1:8000` — the authenticating proxy. You cannot pick a different port or
host, you cannot open a shell, and you cannot reach the unauthenticated model
port directly. Every tunnel is recorded in CloudTrail against your certificate's
CN, so usage is attributable to you personally.

---

## Reference

| | |
|---|---|
| Full setup guide | [`access/QUICKSTART.md`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/QUICKSTART.md) |
| Observability policy | [`OBSERVABILITY-POLICY.md`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/OBSERVABILITY-POLICY.md) |
| Performance findings | [`FINDINGS.md`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/FINDINGS.md) |
| Admin runbook | [`access/ADMIN-RUNBOOK.md`](https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm/-/blob/main/access/ADMIN-RUNBOOK.md) |
| Repo | https://gitlab.com/vd-software/dataplatform/data-processing/vd-selfhosted-llm |

**Owner:** @haipvh — ping for keys, access, and capacity questions.

## What it costs

Usage is tracked per person. The figures are **infrastructure cost**, not a market
rate: the GPU box is $23.29/hour on spot, and the per-token prices are that hourly
cost divided by what the box can actually push through — so a fully-used hour adds
up to the real bill.

| | per 1M tokens |
|---|---|
| Input (prompt) | **$0.5381** |
| Output (generated) | **$2.5202** |
| Cached input | **$0.0538** — a repeated prefix costs a tenth |

Roughly what a turn costs:

| | |
|---|---|
| Small question (20K context, 800 out) | ~$0.013 |
| Long-context turn (150K, 2K out) | ~$0.086 |
| Big refactor (400K, 6K out) | ~$0.23 |

Output is ~4.7x the price of input, and cached input is ~10x cheaper than fresh
input — which is the arithmetic behind "stay in one session". Re-sending the same
context is nearly free; making the model *write* more is what costs.
