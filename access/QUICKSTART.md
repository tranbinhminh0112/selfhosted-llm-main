# Self-hosted coding model — team quickstart

**Updated 2026-09-16.** The model changed and the commands were renamed.

> ### If you were set up before 2026-09-16, read this first
> * The wrappers are now `claude-sh` / `codex-sh` / `cursor-sh` / `pi-sh`
>   (`-sh` = self-hosted, so the names survive the next model change). The old
>   `*-glm` commands are gone — delete them and copy the new ones.
> * The model id is `deepseek-v41-flash`. `glm-5-3-flash` returns
>   `400 Invalid model name`.
> * Your **API key and certificate are unchanged**. The key file moved to
>   `~/.config/vd-llm/api-key`, but the old `~/.config/glm-llm/api-key` is still
>   read as a fallback, so you do not have to move it today.
> * Codex only: the provider id changed `glm_local` → `selfhosted`. Your old
>   `[model_providers.glm_local]` block is inert — delete it when convenient.

**Where it runs.** The GPU box is **8x H100 (p5.48xlarge) in us-west-1**, reached
over a private VPC peering link. The Tokyo box you tunnel to has no GPU any more
— it is the gateway that holds your key, the routing and the usage log. Same
endpoint, same port, nothing to change on your side.

⚠️ **The GPU box is a spot instance**, so AWS can reclaim it. Requests fail rather
than hang if that happens. Ping in the channel and it will be brought back.

| | |
|---|---|
| Model | `deepseek-v41-flash` (MoE, 40 layers, 384 routed experts + 1 shared, 6 active per token, FP8 weights) |
| Context window | **524,288 tokens (512K)** — the checkpoint supports 1M; we serve 512K |
| Concurrency | **32 sequences for the whole team** |
| Endpoints | `/v1/messages` (Claude Code), `/v1/responses` (Codex), `/v1/chat/completions` |
| Local port | **19443** (not 8000 — that collides with dev servers) |

## 0. What you need from @haipvh

Only your **API key** (starts `sk-`) — per person, so usage and limits are yours.

**No new certificate.** You use the Roles Anywhere cert you already have
(`~/.aws/ra/<you>.pem`, the one behind `[profile dp]`). You get back a
`[profile llm]` block to paste into `~/.aws/config`; it points at the same cert
and key, just a different role.

That role can do one thing: forward `127.0.0.1:8000` on this one instance. It
denies `SendSSHPublicKey` and `SendCommand`, and the SSM document hard-codes the
destination, so no other port or host is reachable through it. Every tunnel is
recorded in CloudTrail against your certificate's CN.

Save the API key:

```bash
mkdir -p ~/.config/vd-llm && chmod 700 ~/.config/vd-llm
printf 'sk-YOUR-KEY-HERE\n' > ~/.config/vd-llm/api-key
chmod 600 ~/.config/vd-llm/api-key
```

## 1. Prerequisites

- `session-manager-plugin` and the `aws` CLI
- Any of your Roles Anywhere profiles — `dp`, `dm`, `be`, `rs` (same cert behind all four)
- The `[profile llm]` block you were given, in `~/.aws/config`
- Check: `aws --profile llm sts get-caller-identity`

## 2. Install the wrappers

Copy these from `access/` into `~/bin/` and `chmod +x`:

```
sh-tunnel-ensure    claude-sh    codex-sh    cursor-sh    pi-sh
deepseek-agent      swe-worker
```

`sh-tunnel-ensure` opens the tunnel; everything else shares it.

The four `*-sh` scripts run your whole session on the box. `deepseek-agent` and
`swe-worker` are for the opposite case — a session running on Anthropic models
that wants to hand individual jobs to the box. Skip them if you only use
`claude-sh`.

## 3. Nothing else to configure

There is no `~/.ssh/config` entry and no proxy script. The wrapper opens the SSM
port-forward itself.

The old `llmfwd` SSH fallback was **removed on 2026-09-10**. Two independent
things killed it: the box is tagged `Owner=reserved`, so `dp`/`dm`/`be` lost
`ssm:StartSession` on it entirely, and the `llmfwd` account's `authorized_keys`
has been disabled. A retry path that can only ever fail turns a clear error into
a slow one, so it is gone rather than kept "just in case".

## 4. Claude Code

```bash
claude-sh
```

It opens the tunnel itself (on local **19443**), waits for it, and starts Claude
Code against the box. No separate terminal. Run it again later and it reuses the
existing tunnel.

> **Do NOT put `ANTHROPIC_BASE_URL` in `~/.claude/settings.json`.** That file
> applies to *every* Claude Code session, so it will redirect your normal
> Anthropic work at this box and you will get `401` on everything until you find
> and remove it. An earlier version of this doc recommended that; it was wrong.
> The wrapper only affects the process it launches.

Inside a session, `/context` should show **524,288**. If it shows 200,000, the
`CLAUDE_CODE_MAX_CONTEXT_TOKENS` export is not reaching the process.

### Delegating to the box from a normal Claude session

If your session runs on Anthropic models (Opus, Fable) and you only want the
cheap work on our GPU, use `deepseek-agent` instead of `claude-sh`. It spawns a
separate headless agent against the box; your session stays where it is.

```bash
deepseek-agent "summarise what ops/fleet/worker/bootstrap.sh does"
deepseek-agent --dir ops/box "list every file that sets a cooldown"
```

Read-only by default. `--write` allows edits, `--bash` allows commands.

For work that changes code, use `swe-worker`, which adds a file allowlist, a
verify command and a fixed four-line report:

```bash
swe-worker --files "src/parse.py" \
           --verify "python3 -m pytest -q tests/" \
           "parse_row must raise ValueError when delimiter is empty"
```

To have Claude reach for these on its own, copy the "Delegating to the
self-hosted model" section of this repo's `CLAUDE.md` into the `CLAUDE.md` of
the project you are working in — or into `~/.claude/CLAUDE.md` if you want it
everywhere. Full reference: `access/DEEPSEEK-AS-AGENT.md`.

Both scripts clear the environment before starting the inner agent, so your own
`ANTHROPIC_*` settings cannot leak into it. Without that the inner agent would
quietly bill your Anthropic account instead of the box, and the answer would
still look right.

## 5. Codex CLI

Codex 0.153.0 talks to `/v1/responses` (`wire_api = "chat"` was removed
upstream). In `~/.codex/config.toml` — **not** a project-level file, where
`model_providers` is ignored:

```toml
model = "deepseek-v41-flash"
model_provider = "selfhosted"

[model_providers.selfhosted]
name = "DeepSeek-V4.1-Flash (self-hosted)"
base_url = "http://localhost:19443/v1"
env_key = "SH_API_KEY"
```

Or just use the wrapper, which handles the tunnel and the provider entry:

```bash
codex-sh exec --skip-git-repo-check "your prompt"
```

## 6. Cursor

Cursor stores its model config in an encrypted local DB, so it cannot be
scripted. Run:

```bash
cursor-sh
```

It opens the tunnel and prints the two values to paste into
**Settings → Models → OpenAI API**: the base URL `http://localhost:19443/v1` and
your key. Add `deepseek-v41-flash` as a custom model name. Leave the tunnel running.

## 7. pi

```bash
pi-sh
```

It writes `~/.pi/agent/models.json` for you. Two settings there matter and are
easy to lose if you hand-edit: `contextWindow: 524288` (pi defaults to 128000, so
it will truncate silently) and `compat.supportsDeveloperRole: false`.

## What to expect

- **32 concurrent sequences for everyone.** The KV pool holds ~7.2M tokens,
  which is about 14 sessions at a *full* 512K context and many more at the
  context lengths people actually run at. Several simultaneous agent sessions is
  now comfortable.
- **Time to first token is the slow part**, not generation — the box re-reads the
  whole prompt. Measured on an idle box: a short reply lands in ~0.25s, a
  100K-token context takes ~8s before the first token, and 480K takes ~40s.
  Generation runs around 140 tokens/s. Under real load, add queueing to all of
  these; they are floors, not p95s.
- **Staying in one session is much faster than restarting.** Repeated context is
  served from cache — a GPU pool plus a 1.2 TB host-RAM tier on the worker —
  instead of being recomputed.
- **It is a reasoning model**: expect a `thinking` block before the answer. On raw
  API calls set generous `max_tokens` — a small budget can be consumed entirely by
  reasoning, returning empty `content`. (64 tokens is not enough; 400+ is fine.)
- **You can dial the thinking up or down** with `reasoning_effort`. Valid values are
  `none`, `low`, `high` (the default), `xhigh` and `max` — or any integer 1–100 if
  you pass it in `chat_template_kwargs`. Measured on a debugging prompt: `none`
  ~530 output tokens in 1.8s, `high` ~1,280 in 4.5s, `xhigh` ~4,000 in 14s. The
  jump is between `high` and `xhigh`; `max` is barely different from `xhigh` and
  costs the same. If your client sends `medium` or `minimal` (Codex and Cursor do
  by default) the proxy translates it for you — `medium` behaves like `high`.
  Claude Code's thinking budget works normally; it does not go through this.

- **No images.** The engine runs `--language-model-only` (that flag is what makes a
  476 GB multimodal checkpoint fit on 8 GPUs), so pasting a screenshot returns
  `At most 0 image(s) may be provided in one prompt`. Describe it, or paste the
  text. Two of these hit the endpoint on 2026-09-17.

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

## If something breaks

| Symptom | Cause |
|---|---|
| `401` | Missing/invalid key, or an old `ANTHROPIC_AUTH_TOKEN=local` |
| `401` on your *normal* Claude too | You have an `env` block in `~/.claude/settings.json` — remove it |
| `InvalidInstanceID.NotFound` | Missing `AWS_REGION=ap-northeast-1` |
| `SendSSHPublicKey ... not authorized` | Expected — the `llm` role cannot open a shell |
| `InvalidParameters` | You passed `portNumber`. The document has no such parameter — the destination is fixed |
| `AccessDenied` on `StartSession` | You passed a document other than `vd-llm-portforward-8000` |
| `TargetNotConnected` | The box is stopped, or its SSM agent is down |
| Tunnel won't start | Expired cert: `aws --profile <yours> sts get-caller-identity` |
| `500 Cannot connect to host` | The GPU worker is restarting — ~6 min to load the model, ~8 if its local copy was wiped. Wait, then retry. |
| `400 Invalid model name` | You are still asking for `glm-5-3-flash`. Use `deepseek-v41-flash`, or re-copy the wrappers. |
| `command not found: claude-glm` | Renamed to `claude-sh`. Copy the new wrappers from `access/`. |
| `/context` shows 200,000 | `CLAUDE_CODE_MAX_CONTEXT_TOKENS` not set |
