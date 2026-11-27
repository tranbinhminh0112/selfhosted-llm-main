# Delegating work from Opus to the self-hosted DeepSeek

Opus orchestrates; DeepSeek does the bulk reading, grepping and drafting on our
own GPU. Measured below at **~$0.01 per agent turn**.

## Why this is a wrapper script and not a subagent

Claude Code resolves **one `ANTHROPIC_BASE_URL` per process**. A native subagent
(`.claude/agents/*.md`) runs *inside* the calling process, so it always reaches
the same endpoint as the main session — there is no per-agent base URL, key or
provider. So `model: deepseek-v41-flash` in agent frontmatter cannot work, and
neither can any settings.json arrangement.

The only way to put a different model behind an agent is to **spawn a process
pointed at a different endpoint**. `access/deepseek-agent` is that process: a
headless `claude -p` with the endpoint, key and all five model slots set to ours.

What you get is a real agent, not a completion: its own 524288-token context, its
own tool loop, its own working directory. Opus pays for the task text and the
answer; the file reads, greps and retries happen on the p5.

## Install

```bash
install -m755 access/deepseek-agent access/sh-tunnel-ensure ~/.local/bin/
deepseek-agent --help
```

Needs what `claude-sh` needs: the key at `~/.config/vd-llm/api-key` (or the
legacy `~/.config/glm-llm/api-key`), `aws --profile llm`, and
`session-manager-plugin`. The tunnel is opened on demand and reused.

## Use

```bash
deepseek-agent "summarise what ops/fleet/worker/bootstrap.sh does"
deepseek-agent --dir ops/box "list every file that sets a cooldown"
deepseek-agent --write "fix the typo in FINDINGS.md line 12"
deepseek-agent --bash --write --max-turns 40 "make pytest pass in tests/"
deepseek-agent --json "..." | jq -r .result
echo "long task text" | deepseek-agent --stdin
```

| flag | effect |
|---|---|
| *(default)* | `Read,Grep,Glob` — read-only |
| `--write` | adds `Edit,Write,NotebookEdit`, sets `--permission-mode acceptEdits` |
| `--bash` | adds `Bash` |
| `--dir PATH` | working directory for the agent |
| `--max-turns N` | tool-loop bound (default 25) |
| `--json` | full result envelope instead of text |
| `--stdin` | read the prompt from stdin |

**Writing and shell are opt-in per call.** Delegating to a cheaper model is
exactly when an unreviewed edit is most likely, so these are not defaults anyone
can forget to unset. Verified: without `--write` the agent reports what it would
change and leaves the file alone.

`WebSearch` and `WebFetch` are always disallowed — vLLM 400s on Anthropic's
hosted tools. (`strip_server_tools.py` also drops them at the proxy; this is the
second belt.)

## Making Opus delegate on its own

Put this in `CLAUDE.md` (project or `~/.claude/CLAUDE.md`):

```markdown
## Delegating to the self-hosted model
`deepseek-agent` runs a full Claude Code agent on our own GPU for ~$0.01/turn.
Prefer it over doing the work inline for: reading or summarising files you do
not need verbatim in context, wide greps across many files, first-draft code,
mechanical edits, and test-failure triage. Call it with Bash:
  deepseek-agent --dir <path> "<self-contained task>"
Add --write only when the task is meant to change files; add --bash only when it
must run commands. Keep the judgement, the review and the final answer here:
delegate the reading, not the deciding.
```

Two things make delegation actually pay off:

- **Make the task self-contained.** The agent shares no context with this
  session. A task that needs three paragraphs of background to state is usually
  cheaper done inline.
- **Ask for a small answer.** The point is that the 40 files it read never enter
  the Opus context. "Summarise in 10 lines" keeps that true; "show me everything
  you found" throws the saving away.

If you would rather have it appear in the Agent tool's list, a thin
`.claude/agents/deepseek.md` whose body is "run `deepseek-agent <task>` via Bash
and return its output verbatim" works — at the cost of a wrapper agent's tokens
on top. The Bash call is strictly cheaper.

## `swe-worker`: the same agent with a contract

`access/swe-worker` wraps `deepseek-agent` for software-engineering tasks. A
worker model told "fix the bug" will wander, rewrite neighbouring code and
answer at length. A scope, a verify command and a fixed report shape remove all
three.

```bash
swe-worker --files "src/parse.py" \
           --verify "python3 -m pytest -q tests/" \
           "parse_row must raise ValueError when delimiter is empty"

swe-worker --read-only --files "ops/**" "list every unit that starts the engine"
```

| flag | effect |
|---|---|
| `--files GLOB` | what the worker may modify (repeatable) |
| `--verify CMD` | command it must make pass; it iterates, 3 attempts, then reports `blocked` |
| `--read-only` | investigate only; no edits |
| `--dir PATH` | repository root |
| `--max-turns N` | 40, or 15 with `--read-only` |

The report is fixed at four fields and capped at 15 lines, which is what keeps
the orchestrator's context small: the worker reads forty files, the orchestrator
reads four lines.

```
STATUS: done | partial | blocked
FILES: path:line -- what changed
VERIFY: <command> -> pass | fail
NOTES: at most 3 lines
```

`--verify` implies `--bash`, because a worker that cannot run the test cannot
know whether it is finished. The prompt forbids editing or weakening the
verification, and `--files` is the enforcement that does not rely on the worker
cooperating — keep the tests for the behaviour being implemented *out* of the
allowlist and write them yourself.

**Measured on a real task** (2026-09-22, scratch repo with one failing test):
worker produced a 2-line diff, left the test file untouched, reported
`STATUS: done`, and `pytest` independently confirmed 2 passed. Given a task
needing a file outside `--files`, it reported `STATUS: blocked`, changed
nothing, and additionally caught that the task's premise was wrong.

## Cost, measured

One 3-turn edit task, 2026-09-22:

```
LiteLLM_SpendLogs:  18,643 / 18,791 / 19,080 prompt tokens, ~$0.0103 per turn
Total real cost:    ~$0.031
```

The ~18.6k prompt tokens per turn are the Claude Code harness — system prompt and
tool definitions — not your task. That is the floor per delegation, so batch
small questions into one call rather than issuing five.

**Ignore `total_cost_usd` in `--json` output.** The CLI prices with its built-in
catalogue, which has no entry for our model; it reported `$0.28977` for the run
that actually cost `$0.031`, a ~10x overstatement. The authoritative number is
`LiteLLM_SpendLogs`, which also attributes it to your key.

## Gotchas

- **`env -i` is load-bearing.** The wrapper clears the environment before
  exec'ing `claude`. Without it, the calling Opus session's own `ANTHROPIC_*`
  variables are inherited and the "DeepSeek" agent quietly bills Opus — a failure
  with no symptom, because the answer still looks right.
- **`[claude-code:unrecognized_model]` on stderr is expected.** The CLI has no
  catalogue entry for `deepseek-v41-flash`. `CLAUDE_CODE_MAX_CONTEXT_TOKENS`
  is set explicitly so auto-compact uses the real 524288 window and not the
  200k it would otherwise assume.
- **Images: 16 per prompt**, trimmed oldest-first at the proxy rather than
  rejected (`cap_images.py`).
- **Codex-style `/v1/responses` is not what this uses** — the CLI speaks
  `/v1/messages`, which has always worked against this model.
