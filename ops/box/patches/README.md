# vLLM patches applied to the running container

The image is `glm53:sm120-v5` and the container runs `--rm`, so patches are
applied by **bind-mounting a file over the one in site-packages** from
`vllm-glm.service`, not by rebuilding. That keeps the patch visible in the unit,
trivially reversible (delete one `-v` line), and version-controlled here.

vLLM version in the image: `0.1.dev20051+g487ecf187`

## `scheduler.py` — hybrid KV cache groups

**Fixes an engine-fatal crash.** `_update_requests_with_invalid_blocks()` did:

```python
# TODO (davidb): add support for hybrid memory allocator
(req_block_ids,) = self.kv_cache_manager.get_block_ids(req_id)
```

`get_block_ids()` returns one block-id list **per KV cache group**. That
destructuring assumes exactly one. GLM-5.3-Flash registers **five** (hybrid
sparse MLA + KDA linear attention + KpoolTail):

```
Registered KV caches: num_groups=5, num_segments=24, num_blocks=464
```

so the path raised `ValueError: too many values to unpack (expected 1)`, which
is fatal to EngineCore rather than to the request. Upstream's own TODO says this
is unsupported.

**Reachable only via an external KV connector reporting a failed load**, which is
why it lay dormant until Mooncake was enabled. Observed 2026-09-10 07:13:11 UTC:
one slow Mooncake fetch (`load_get_avg_ms=8271`) failed, `Worker_TP3: Failed to
get 53 Mooncake keys`, engine dead, ~9 minute outage. Failure-to-crash ratio that
boot was 1:1 — there is no survivable path on this model.

**The fix** scans every group and truncates at the *earliest* invalid block
across all of them. The asymmetry is deliberate: truncating earlier than
necessary only costs recomputation, while truncating later would reuse a block
whose KV load failed. For a single-group model the iteration order is identical
to upstream, so behaviour there is unchanged.

### Files

| | |
|---|---|
| `scheduler.py.orig` | pristine copy from the image, for diffing |
| `scheduler.py` | patched, bind-mounted into the container |
| `patch_scheduler_hybrid_kv_groups.py` | regenerates the patch; idempotent, refuses to apply if upstream anchors moved |

### Re-applying after an image upgrade

The patch anchors on exact upstream source. **If the image changes, do not
assume it still applies** — the script fails loudly rather than half-patching:

```bash
ssh llm.rs 'docker exec vllm_engine_sm120 cat \
  /usr/local/lib/python3.12/dist-packages/vllm/v1/core/sched/scheduler.py' \
  > ops/box/patches/scheduler.py.orig
cp ops/box/patches/scheduler.py.orig ops/box/patches/scheduler.py
python3 ops/box/patches/patch_scheduler_hybrid_kv_groups.py ops/box/patches/scheduler.py
scp ops/box/patches/scheduler.py llm.rs:/opt/llmstack/patches/scheduler.py
ssh llm.rs 'sudo systemctl restart vllm-glm.service'
```

Then confirm the patch is actually live, which is not the same as the file being
on disk:

```bash
ssh llm.rs 'docker exec vllm_engine_sm120 grep -c "PATCHED (hybrid KV groups)" \
  /usr/local/lib/python3.12/dist-packages/vllm/v1/core/sched/scheduler.py'   # -> 1
```

Drop the patch entirely once upstream supports the hybrid memory allocator:
remove the `-v` line from `vllm-glm.service` and delete this directory.

## `unquantized.py` — `marlin`/`emulation` fall through on unquantized layers

**Fixes an engine-fatal init error, NVFP4 test unit only** (`vllm-glm-nvfp4.service`
mounts it; the FP8 production unit does not). `--moe-backend` is one global
flag. `nvidia/GLM-5.3-Flash-NVFP4` stores its MTP layer 45 in BF16, so after
`exclude-mtp-layer.py` marks it unquantized, `select_unquantized_moe_backend`
received `marlin` and raised
`moe_backend='marlin' is not supported for unquantized MoE` after all 45 NVFP4
layers had loaded (2026-09-11 05:32 UTC). Upstream lets `humming` (quantization-only) fall through to auto for exactly
this case. Falling through to auto was tried first (attempt 4): auto chose
FlashInfer CUTLASS, whose SM120 kernel is JIT-compiled at boot and failed on a
missing `nvrtc.h` after 9 minutes. The patch therefore maps `marlin` and
`emulation` to `triton` on unquantized layers — the one BF16 MoE path with no
JIT — a few lines at `unquantized.py:289`.
`unquantized.py.orig` is the image's file for diffing.

## `v0.28/scheduler.py` — the same hybrid-KV fix for the cookbook-era image

`vllm/vllm-openai:glm53-flash` is a moving tag. On 2026-09-12 it served
`vllm 0.28.1rc1.dev580+g385dce36b` (digest
`sha256:819ec9c063412e5730d1b0e82046ba540d1bf991f3c4f661a849aae8a0c52374`,
FlashInfer 0.6.18, `flashinfer_mla_sparse_sm90.py` with NoPE + fp8 KV support —
what the vLLM recipe's H100 `--kv-cache-dtype fp8` relies on). Its
`_update_requests_with_invalid_blocks` still has the single-group
destructuring (line 3072), so `patch_scheduler_hybrid_kv_groups.py` was run
against that file; result here, keyed by directory because the top-level
`scheduler.py` only fits the pinned `0.1.dev20051+g487ecf187` build. The
Hopper worker profile mounts this one.

## `v0.28/flashinfer_mla_sparse_sm90.py` — fp8 KV on Hopper with the vLLM recipe

The vLLM recipe's H100 command (`--kv-cache-dtype fp8`, current
`vllm/vllm-openai:glm53-flash`) selects `FLASHINFER_MLA_SPARSE_SM90`, whose
builder hands `kv_cache_spec.dtype` — vLLM's fp8 **storage** dtype,
`torch.uint8` — to FlashInfer's `plan(kv_data_type=...)`, which rejects it
(`MLA kv_data_type torch.uint8 is not supported`; 2026-09-12 04:16 UTC on the
p5 canary). The run path already views the cache as `float8_e4m3fn`; the
patch passes that same element type to `plan()` when the impl uses an fp8
cache. One expression in `FlashInferMLASparseSM90Builder.__init__`. Nothing
here is SM120-related; this is the guide's own path.


---

# dsv41-0909/ — patches for the DeepSeek image

A different image and a different tree: `dsv41:flash-0909`
(`vllm/vllm-openai:deepseekv41-flash-0909` = vLLM `0.1.dev20904+g179dd0fa9`).
The patches above belong to the GLM images and must NOT be mounted here — their
fixes are already upstream in this tree, so mounting them would shadow newer
code. Mounted from `ops/fleet/worker/profiles/hopper-deepseek-v41-tp8.env`
(`PATCH_MOUNTS`), same mechanism.

## `mooncake_store_scheduler.py` — an engine-fatal KV-save assertion

**Fixes an engine-fatal crash.** 2026-09-17 04:33:19 UTC, after ~20 h up:

```
mooncake/store/scheduler.py:433 in _apply_current_save_block_ids
    assert block_ids is not None
AssertionError: Missing current block table for store request
                chatcmpl-8567da86fb099d1f-92d2c87b
```

The producer and the consumer of the block-table snapshot disagree about who
needs one. The core builds it (`v1/core/sched/scheduler.py`, ~1294) for new
requests, for cached requests **only where `new_block_ids` is truthy**, and for
live boundary-state offloads. The Mooncake connector then requires an entry for
**every** save job — while its own comment, ~80 lines above the assert, describes
exactly the case the core's filter drops:

> A block is usually allocated before the step that fills it, so reaching a save
> boundary does not imply that this step has new block ids.

So a running request that crosses a save chunk boundary in a step that allocated
it nothing is emitted as a save and omitted from the snapshot. It needs that
coincidence, which is why it fired once in ~20 h of production traffic.

**The fix** drops that one KV save instead of asserting. It deliberately does NOT
fall back to `tracker.allocated_block_ids`, the append-only mirror this snapshot
mechanism replaced: the mirror goes stale after preemption and CoW, so a fallback
could hand the worker block ids belonging to a *different* request and it would
DMA KV out of them. Wrong KV is far more expensive than absent KV — that is the
2026-09-10 garbage-output incident, which persisted in the prefix cache. A
dropped save costs one cache entry on a later prefix hit.

The core's filter is a deliberate optimisation, not an oversight: `get_block_ids()`
copies the whole block table, thousands of ids per request per step at 512K
context. Making it unconditional would be a real long-context regression. The
right upstream fix is on the connector side, which is what this patch does.

Files: `mooncake_store_scheduler.py.orig` (verbatim from the image),
`patch_mooncake_store_block_table.py` (the transform; refuses to run if the
`.orig` has drifted), `mooncake_store_scheduler.py` (the result),
`test_mooncake_store_block_table.py` (15 assertions, run INSIDE the container —
it loads both copies and proves the `.orig` asserts where the patched one drops).

---

# dsv41-0921/ — the Codex client path

Same image, mounted the same way (`PATCH_MOUNTS` in the profile). Kept in its own
directory because it belongs to a different date and a different subsystem.

## `deepseek_v41_tokenizer.py` — the Responses API's text parts

**Fixes a 100% failure rate for one client.** Every `/v1/responses` request this
model has ever seen has failed:

```
400 DeepSeek V4.1 supports text and image content only; got 'input_text'
```

`input_text` is how the **Responses API** spells a text content part; `text` is
the **Chat Completions** spelling. Codex 0.153.0 talks to `/v1/responses` only
(`wire_api = "chat"` was removed upstream), so every Codex turn carries
`input_text` and every Codex turn dies before inference. `LiteLLM_SpendLogs` for
`api_base LIKE '%/responses'`:

| day | model | outcome |
|---|---|---|
| 2026-09-09 / 09-10 | `glm-5-3-flash` | 2 success (+31 box-down failures) |
| 2026-09-21 | `deepseek-v41-flash` | **2 attempts, 2 failures, 0 successes** |

It worked on GLM and broke the day the model changed. Nobody reported it for five
days, which says how many people use Codex here — but `access/codex-sh` ships in
the team bundle and its header claims this path works, so it was advertised.

**Why it happens.** vLLM's Responses endpoint flattens assistant, reasoning,
tool-call and tool-output items into chat messages
(`responses/utils.py::_construct_message_from_response_item`) and then ends with a
bare `return item` — so a *user* item keeps its original content parts. Those
reach the model-specific tokenizer, whose accepted set is narrower than vLLM's own
generic parser:

```
deepseek_v41.py        text, image_url, input_image, image_pil
chat_utils.py          text, input_text, output_text, refusal, thinking,
  (MM_PARSER_MAP)      image_url, input_image, image_pil, audio, video, ...
```

The generic parser has handled `input_text` since the Responses API landed. The
tokenizer was written against the older vocabulary and never caught up.

**Why the proxy cannot fix it.** The cheap fix — rewrite `input_text` → `text` in
a LiteLLM pre-call hook, the way `clamp_reasoning_effort.py` rewrites effort names
— does not work. vLLM validates the body against the OpenAI TypedDicts *before*
rendering, and `ResponseInputTextParam.type` is `Literal["input_text"]`. Measured
against the live engine, the proxy can only choose which 400 the user gets:

```
part type "input_text"   400 supports text and image content only
part type "text"         400 240 validation errors ... Input should be 'input_text'
content as a plain str   200                     <- the workaround, see below
```

**The fix** widens one branch — `("text", "input_text", "output_text")` — and
nothing else. Unknown part types (`input_file`, `input_audio`, `refusal`,
`thinking`) still 400, deliberately: silent rewriting is how GLM's `max` default
hid for a week. `thinking` in particular is reasoning content, and concatenating
it into `content` would corrupt the prompt rather than fail loudly.

**This patch alone does not make Codex work.** A second 400 sits behind the
first: Codex sends `reasoning: {"effort": "medium", "summary": "auto"}`, and
vLLM maps that effort into the tokenizer's `chat_template_kwargs`, where
`medium` is rejected exactly as it is on the chat path. `clamp_reasoning_effort.py`
now handles the nested shape too — that half is a LiteLLM recreate and can ship
independently of this patch.

**The bridge was tested as an interim and rejected.**
`use_chat_completions_api: true` makes LiteLLM translate `/v1/responses` into a
chat completion (`_bridges_to_chat_completions`), so `input_text` never reaches
the engine — verified non-streaming, streaming and a full tool round trip. But
LiteLLM forwards the whole `reasoning` object as `reasoning_effort` once it has
more than one key (`{"effort":"high"}` 200, `{"effort":"high","summary":"auto"}`
400 `input: <dict of 2 items>`), and Codex always sends both. It also degrades
reasoning to one summary chunk instead of 18 incremental deltas. See the comment
in `litellm-config.yaml`.

Files: `deepseek_v41_tokenizer.py.orig` (verbatim from the image),
`patch_responses_content_parts.py` (the transform; refuses to run if the `.orig`
has drifted), `deepseek_v41_tokenizer.py` (the result),
`test_responses_content_parts.py` (22 assertions, run INSIDE the container — it
loads both copies and proves the `.orig` raises where the patched one renders,
that images still work alongside Responses text, and that unknown types still
raise).

### Deploying it — order matters

`PATCH_MOUNTS` is a bind mount, and docker creates a **directory** when the host
source is missing. Mounting a directory over `vllm/tokenizers/deepseek_v41.py`
turns every start into an ImportError, and the unit is `Restart=always` — so a
profile that names a patch the box does not have is a crash loop, not a clean
failure. Ship the file first:

```bash
# 1. the patch, BEFORE anything references it
scp ops/box/patches/dsv41-0921/deepseek_v41_tokenizer.py p5.rs:/tmp/
ssh p5.rs 'sudo install -m644 -o root -g root \
    /tmp/deepseek_v41_tokenizer.py \
    /opt/llmstack/patches/deepseek_v41_tokenizer-dsv41-0921.py'

# 2. then the profile that mounts it (also carries --limit-mm-per-prompt 16)
scp ops/fleet/worker/profiles/hopper-deepseek-v41-tp8.env p5.rs:/tmp/
ssh p5.rs 'sudo install -m644 /tmp/hopper-deepseek-v41-tp8.env \
    /opt/llmstack/profiles/hopper-deepseek-v41-tp8.env'

# 3. restart the engine (~6 min weight load; the endpoint 502s throughout)
ssh p5.rs 'sudo systemctl restart vllm-worker@hopper-deepseek-v41-tp8.service'

# 4. verify BOTH mounts are files, not directories
ssh p5.rs 'docker inspect vllm_engine --format "{{range .Mounts}}{{.Source}}{{println}}{{end}}" \
           | xargs -r -n1 sh -c "test -f \$0 && echo OK \$0 || echo DIR \$0"'

# 5. and that the 400 is gone
ssh p5.rs 'curl -s localhost:8001/v1/responses -H "Content-Type: application/json" \
  -d "{\"model\":\"deepseek-v41-flash\",\"input\":[{\"type\":\"message\",\"role\":\"user\",
       \"content\":[{\"type\":\"input_text\",\"text\":\"Reply with the single word OK.\"}]}],
       \"max_output_tokens\":2048}" | head -c 300'
```

Then raise `IMAGE_CAP` 4 → 16 in the hub's `docker-compose.yml` to match the
profile's `--limit-mm-per-prompt`, and drop `use_chat_completions_api` from
`litellm-config.yaml` if it was turned on as the interim.
