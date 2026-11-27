# vd-selfhosted-llm

## Delegating to the self-hosted model

`deepseek-agent` runs a full Claude Code agent on our own GPU for ~$0.01/turn
(measured, `LiteLLM_SpendLogs`). Prefer it over doing the work inline for:
reading or summarising files you do not need verbatim in context, wide greps
across many files, first-draft code, mechanical edits, and test-failure triage.

```bash
deepseek-agent --dir <path> "<self-contained task>"
```

Add `--write` only when the task is meant to change files; add `--bash` only
when it must run commands. Both are off by default.

Keep the judgement, the review and the final answer here: **delegate the
reading, not the deciding.**

Two things decide whether a delegation pays off:

- **Make the task self-contained.** The agent shares no context with this
  session. A task needing three paragraphs of background to state is usually
  cheaper done inline.
- **Ask for a small answer.** The point is that the 40 files it read never
  enter this context. "Summarise in 10 lines" keeps that true.

There is a floor of ~18.6k prompt tokens per turn (the Claude Code harness, not
your task), so batch small questions into one call rather than issuing five.

Full reference, including why this is a wrapper script and not a native
subagent: `access/DEEPSEEK-AS-AGENT.md`.

## Using the worker for software engineering

`swe-worker` is `deepseek-agent` plus a contract: a scope, a verify command, and
a fixed report shape. Use it instead of raw `deepseek-agent` whenever the task
changes code.

```bash
swe-worker --files "src/parse.py" \
           --verify "python3 -m pytest -q tests/" \
           "parse_row must raise ValueError when delimiter is empty"
```

It answers in exactly this shape, and nothing else:

```
STATUS: done | partial | blocked
FILES: path:line -- what changed
VERIFY: <command> -> pass | fail
NOTES: at most 3 lines
```

That shape is the reason to use it. The worker reads forty files; you read four
lines.

### The orchestrator's rules

**Always pass `--verify` when the task changes behaviour.** A worker with no
command to run cannot know whether it is finished, so it guesses, and it guesses
optimistically.

**Never put the tests for the behaviour being implemented inside `--files`.**
The contract forbids weakening a test, but scope is the enforcement that does
not depend on the worker cooperating. Write the test yourself, then let the
worker make it pass.

**One task per worker.** Two tasks in one call share a context and a report, and
a partial failure becomes unattributable. Independent tasks go out as several
calls in one message; they run concurrently.

**Read the report, then read the diff.** The report is the worker's claim.
`git diff` is the evidence. On the run that produced this section the claim was
accurate — and it is still a claim.

**A `blocked` report is a useful result, not a failure.** It usually means the
scope was wrong or the task's premise was. Fix the input rather than widening
`--files` reflexively.

### Splitting work

You are the expensive model. Keep the parts that need judgement — deciding what
to build, choosing the seam, reviewing the diff, talking to the user — and hand
over the parts that need reading and typing: locating call sites, mechanical
edits across many files, making a named test pass, first drafts, triage of a
failing suite.

Give the worker the whole spec up front. It cannot ask you a question, and a
task that needs three paragraphs of background to state is cheaper done inline.
