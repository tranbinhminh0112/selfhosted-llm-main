**The self-hosted coding model has changed — new model, new command names** 🔁

We now serve **DeepSeek-V4.1-Flash** instead of GLM-5.3-Flash. The model id you
pass to any client is **`deepseek-v41-flash`**. **512K context**, tool-calling,
per-person keys, per-person usage tracking.

⚠️ **If you were already set up, two things break today.** The old `claude-glm` /
`codex-glm` / `cursor-glm` / `pi-glm` commands are gone, and the model id
`glm-5-3-flash` now returns `400 Invalid model name`. Grab the new wrappers
(below) — your API key and certificate are unchanged, and the old key file path
still works.

**Why:** the Tokyo GPU box was retired. The model now runs on 8x H100 in
us-west-1; Tokyo is just the gateway you tunnel to. Same endpoint, same key.

**If you're new — DM me for your API key.** No new certificate. You'll also get a
`[profile llm]` block for `~/.aws/config`; it reuses the Roles Anywhere cert you
already have behind `[profile dp]` / `dm` / `be` / `rs`, against a different role.

**Setup / re-setup:**
```
# 1. save the key (skip if you already have one -- the old path still works)
mkdir -p ~/.config/vd-llm && chmod 700 ~/.config/vd-llm
printf 'sk-YOUR-KEY\n' > ~/.config/vd-llm/api-key && chmod 600 ~/.config/vd-llm/api-key

# 2. copy the wrappers from access/ into ~/bin and chmod +x
#    sh-tunnel-ensure  claude-sh  codex-sh  cursor-sh  pi-sh
#    (plus deepseek-agent + swe-worker if you run Claude Code on Anthropic
#     models and want to delegate single jobs to the box -- see QUICKSTART 4)
#    (delete the old *-glm ones)

# 3. run one -- it opens the tunnel itself
claude-sh
```
`-sh` is for *self-hosted*, so the names survive the next model change. The
wrappers open an SSM port-forward on local **19443**; no `~/.ssh/config`, no SSH
fallback.

🔒 The `llm` **role** can do exactly one thing: forward `127.0.0.1:8000` on one
box. It denies `SendSSHPublicKey`, `SendCommand` and every other SSM document.
Every tunnel is logged in CloudTrail against your certificate's CN — please don't
share certs; attribution and revocation both depend on them being yours.

🚫 **Do NOT put `ANTHROPIC_BASE_URL` in `~/.claude/settings.json`** — that hits
*every* Claude session and you'll get 401 on your normal Anthropic work too. The
wrapper scopes it to one process.

**What to expect:**
- **32 concurrent sequences**, up from 12. Several agent sessions at once is now
  fine; the KV pool holds roughly 14 sessions at *full* 512K, many more at normal
  context lengths.
- Short replies land in about a quarter-second. Long prompts are the slow part:
  reading a 100K-token context takes ~8s before the first token, ~40s at 480K.
  Those are idle-box numbers — under load, add queueing.
- **It's a reasoning model**: expect a `thinking` block before the answer. On raw
  API calls give it generous `max_tokens`, or reasoning eats the whole budget and
  you get empty content back.
- **Staying in one session beats restarting** — repeated context is served from
  cache instead of re-read.
- ⚠️ **The GPU box is a spot instance.** AWS can reclaim it. You'd see requests
  fail rather than hang; if that happens, ping here.

Setup for all four clients + troubleshooting in `access/QUICKSTART.md`.
