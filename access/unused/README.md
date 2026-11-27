# Superseded

Kept for reference only — do not follow these.

* `codex-hooks.json`, `ensure-llm-tunnel.sh` — from the era when each tool needed
  its own tunnel-management hook. Replaced by `sh-tunnel-ensure`, which the four
  `*-glm` wrappers share and which opens the tunnel itself.
* `claude-settings-snippet.json` — put `ANTHROPIC_BASE_URL` into
  `~/.claude/settings.json`. That file applies to EVERY Claude Code session, so
  it redirects normal Anthropic work at this box and 401s everything until found
  and removed. It actually happened. Use `claude-sh`, which scopes the override
  to one process.
* `new-llm-cert.sh`, `sign-llm-cert.sh` — the LLM-only certificate pipeline
  (`OU=vd-dataplatform-llm-user`). Not used: the CA private key was not
  available, so the team reuses the certs it already holds
  (`OU=vd-dataplatform-ssh-access`) and the LLM role's trust policy accepts that
  OU. Kept because they are the *only* way to get a real port-forward-only
  boundary — see "What this does NOT give you" in `../ADMIN-RUNBOOK.md`. If the
  CA key resurfaces, these still work and the trust policy already accepts the
  LLM OU alongside the SSH one.
* `rolesanywhere-llm-trust-policy.original-template.json` — the unfilled original
  (`REPLACE_WITH_YOUR_CA_COMMON_NAME`, and `StringLike` on `vd-dataplatform-*`).
  Never apply it: the placeholder issuer CN matches nothing, so it denies
  everyone, and the wildcard OU would admit any future `vd-dataplatform-*` OU
  including ones minted for unrelated systems. Kept only to show what changed.
* `ssm-ssh-proxy-nokey` — the SSH-over-SSM proxy for the `llmfwd` forward-only
  account. Retired 2026-09-10: the box is tagged `Owner=reserved`, so `dp`/`dm`/
  `be` lost `ssm:StartSession` on it, and the `llmfwd` account is locked with its
  `authorized_keys` disabled. The path cannot succeed for anyone, so keeping it
  as a "fallback" only converted a clear failure into a slow one.
