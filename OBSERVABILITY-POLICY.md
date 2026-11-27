# Observability policy: METRICS ONLY — no prompt or completion content

Decision (user, 2026-09-08): the observability stack records **metrics and metadata only**.
Engineers' prompts and the model's completions are their source code; none of it is stored.

**Status 2026-09-09: implemented and verified.** Langfuse *is* deployed (user's call),
running with content redaction on. See "Verification" below.

## What we DO collect
* vLLM Prometheus metrics (`/metrics`): requests running/waiting, TTFT and inter-token
  latency histograms, GPU KV cache usage, prefix cache hit rate, spec-decode acceptance
  per draft position, preemptions, queue vs inference time.
* LiteLLM spend logs (Postgres): per-key/per-user request counts, tokens in/out, cost.
* Langfuse traces: structure, latency, token counts, `user.id`, `litellm.key_alias` —
  with every content field replaced by the literal `redacted-by-litellm`.
* Container/host metrics: GPU util + memory, CPU, RAM, disk.

## What we DO NOT collect
* Request bodies (messages, system prompts, tool definitions, file contents).
* Response bodies (completions, reasoning traces, tool-call arguments).
* Anything that would reconstruct what an engineer was working on.

## Concrete settings this implies (all currently set)

* **vLLM:** do NOT pass `--enable-log-requests` — it logs prompts to stdout, and docker
  logs are retained.
* **LiteLLM** `litellm_settings:`
  ```yaml
  turn_off_message_logging: true   # redacts content from all callbacks
  ```
  Verified to redact: `messages[].content`, `prompt`/`input`,
  `tool_calls[].function.arguments`, `function_call.arguments`, choice
  `message`/`delta` content, `reasoning_content`, `thinking_blocks`, streaming
  objects, and ResponsesAPI output text + reasoning summaries.
* **LiteLLM** `general_settings:`
  ```yaml
  store_prompts_in_spend_logs: false   # default is already false; pinned explicitly
  ```
  > Correction to the 2026-09-08 version of this file: this key lives in
  > `general_settings`, **not** `litellm_settings`. Set in the wrong block it is
  > silently ignored.
* **nginx ingress must strip the bypass headers.** LiteLLM honours a
  *client-supplied* `LiteLLM-Disable-Message-Redaction: true`, which takes
  precedence over `turn_off_message_logging`, and there is **no server-side
  setting to forbid it**. LiteLLM cannot strip it from itself, so the whole
  policy depends on the hop in front:
  ```nginx
  proxy_set_header LiteLLM-Disable-Message-Redaction "";
  proxy_set_header litellm-disable-message-redaction "";
  proxy_set_header x-litellm-enable-message-redaction "";
  ```
* **Langfuse:** `AUTH_DISABLE_SIGNUP=true` (signup is open by default),
  `TELEMETRY_ENABLED=false`, bound to `127.0.0.1` only, reachable by admin
  port-forward. MinIO needs a lifecycle rule and the project a data-retention
  setting (minimum 7 days), or raw ingestion events accumulate indefinitely.

## Verification

The upstream redaction failures (litellm #9507, #8315) are documented as
**intermittent** and were closed without root cause, so a single clean run proves
nothing. The canary test therefore sends N requests each carrying a unique token in
**both** a message body and a **tool-call argument** (the path most likely to escape
redaction), then greps ClickHouse `events_full` *and* every MinIO object under
`events/`.

Script: `/tmp/canary50.sh` on the box, log at `/opt/llmstack/canary50.log`.

Three gotchas that each produced a **false clean result** on the first attempt:
* Langfuse v4 stores traces in `events_full`, **not** `observations` (which is empty).
* The Chainguard MinIO image has no `awk`, `wget` or `curl` — use `mc ... --json`.
* The redaction marker is lowercase `redacted-by-litellm`; grepping for the
  uppercase constant returns 0 and looks like "no redaction is happening".

Confirmed present in traces (so attribution still works): `user.id`,
`litellm.key_alias`, `llm.token_count.{total,completion,prompt}`, `llm.model_name`,
`llm.request.max_tokens`, `llm.is_streaming`, latency, trace IDs.

Confirmed redacted: `output.value` and `llm.output_messages.0.message.content` both
hold the 19-character string `redacted-by-litellm`.

## Note on Langfuse

With content masked, Langfuse's differentiators (search-in-content, evals,
playground, datasets) are inert by construction — they operate on data we do not
store. What it adds over LiteLLM's own spend logs plus Grafana is per-request trace
waterfalls and session grouping, for six containers. That trade was made
deliberately; if the team later opts a subset of users into content capture, the
infrastructure is already in place and only the policy changes.
