# GLM-5.3-Flash on 4x RTX PRO 6000 Blackwell (SM120) — 2026-09-07

## VERDICT: WORKING (patched vLLM)
Image `glm53:sm120-v1`, built from https://github.com/krzychdre/GLM-5.3-Flash-sm120
Container `vllm_engine_sm120`, port 8000, model name `glm-5-3-flash`.

Stock vLLM and stock SGLang both FAIL on SM120 (see failure matrix below).
The fix is an 8-patch stack on `vllm/vllm-openai:glm53-flash` (0.1.dev20051+g487ecf187).

## Verified results (measured)
- Backend chosen: **FLASHINFER_MLA_SPARSE_SM90** (patch v1 adds it to the cap-12 list)
- MoE: DEEPGEMM Fp8;  KV layout HND
- **GPU KV cache: 1,428,980 tokens** (fp8_e4m3), 5.45x concurrency @262,144 ctx
- Startup to /health: ~380 s
- TTFT: 0.236 s cold, then 0.080 / 0.080 s
- Decode: 108.0 / 111.6 / 123.5 tok/s  (repo reports 171.7 on same HW)
- Output verified coherent + arithmetically correct (multi-step word problem)
- GPU mem: 94,427 / 97,887 MiB per GPU @ --gpu-memory-utilization 0.95

## Why it works
Root cause: `platforms/cuda.py` hardcoded the capability-12 MLA candidates to
[TRITON_MLA, FLASHINFER_MLA_SPARSE_SM120]. The SM120 backend requires the packed
fp8_ds_mla layout (DeepSeek pe_dim=64); GLM-5.3-Flash is NoPE (qk_rope_head_dim=0).
Patch v1 adds FLASHINFER_MLA_SPARSE_SM90 (the NoPE-capable backend), extends its
gate to major in (9,12), and swaps its wrapper fa3->fa2 off-Hopper.
Patch v3 upgrades FlashInfer 0.6.17 -> 0.6.18 nightly (0.6.17 NaNs on every
batch shape on SM120). v6 gates PDL off on SM12x. v7 hardens indexer top-k.
v8 unlocks fp8 KV for FA2 NoPE sparse-MLA on SM12x.

## Failure matrix WITHOUT the patches (for reference)
vLLM stock:  fp8/auto -> `pe_dim must be 64`; bf16 -> no valid backend;
             TRITON_MLA -> sparse not supported.
SGLang nightly-dev-cu13-20260907: trtllm -> Unsupported architecture (SM100);
             tilelang -> needs 151,552 B smem > 101,376 B available;
             flashinfer -> reshape [-1,16,0]; flashinfer_sparse_mla -> arch not
             in _GLM_DSA_MODEL_ARCHS (page layout fixed NOPE=448/ROPE=64);
             flashmla_auto/fa3 -> index_kpool>1 needs FA3/TileLang/TRTLLM, and
             fa3 is sm90-only.

## Hardware note
RTX PRO 6000 Blackwell = SM120 (GB202), NOT SM100 (B200/GB300).
sharedMemPerBlockOptin = 101,376 B vs 228 KB on SM90/SM100. No NVLink (PCIe).

## Launch
See `docker run` in shell history, or adapt
/opt/dlami/nvme/glm53-sm120/launch-glm53-vllm-sm120-tp4.sh
Key flags: --tp 4 --gpu-memory-utilization 0.95 --kv-cache-memory=10934056960
  --max-model-len 262144 --max-num-seqs 6 --kv-cache-dtype fp8_e4m3
  --speculative-config '{"method":"mtp","num_speculative_tokens":4}'
  --load-format fastsafetensors --async-scheduling
Env: TORCH_CUDA_ARCH_LIST=12.0 FLASHINFER_CUDA_ARCH_LIST=12.0a
JIT cache persisted at /opt/dlami/nvme/engine-cache (keeps restarts fast).

## Also on this box
- model-nvme-sync.service: mirrors weights EBS -> /opt/dlami/nvme (3m23s, idempotent)
- Concurrency is capped by --max-num-seqs 6 (tested config, MTP-4).

## 2026-09-08: MTP (speculative decoding) + reasoning_effort

### Launch config that works with MTP at ~1M context

    --kv-cache-memory=7000000000 --block-size 2304 --max-model-len 990720
    --max-num-seqs 12 --kv-cache-dtype fp8_e4m3 --gpu-memory-utilization 0.95
    --speculative-config {"method":"mtp","num_speculative_tokens":4}
    --default-chat-template-kwargs {"reasoning_effort":"high"}
    (NO kv offload: OffloadingConnector is incompatible with MTP, vllm#52735)

Why 7 GB / 990720 and not 8.5 GB / 1048576: `--kv-cache-memory` is a FIXED
reservation, independent of max-model-len. MTP adds the draft layer + larger
CUDA graphs (capture needs **1.06 GiB**), so the old 8.5 GB reservation leaves
too little. Failure ladder observed:
  * kv=7.0GB + ctx=1048576 -> ValueError at admission: needs 6.67 GiB > 6.52 avail
  * kv=8.0GB + ctx=1048576 -> OOM in CUDA graph capture (9 MiB short)
  * kv=7.0GB + ctx=990720  -> WORKS (KV 1,023,817 tok, 1.03x @ max len)
The two failures had *different* causes; lowering ctx 5.5% fixes the first and
frees the 1 GB that fixes the second.

### Throughput: MTP-4 > MTP-2 > no-MTP  (identical config, MTP the only variable)

| workload                | no-MTP | MTP-2 | MTP-4 |
|-------------------------|--------|-------|-------|
| real prompts, c=6       | 198.1  | 249.4 | **333.2** |
| real prompts, c=12      | 298.6  | 310.5 | **436.7** |
| 16K RANDOM tokens, c=12 | 225.3  |  n/a  | 167.3 |

accepted tokens/step: MTP-2 = 2.46 (draft acc 0.73), MTP-4 = 3.06 (draft acc 0.52).
MTP-2 accepts a higher *fraction* but delivers fewer tokens/step; tokens/step wins.

### The benchmark shape decides the answer -- do not trust random-token benches

`vllm bench serve --dataset-name random` feeds random token soup. Speculative
decoding has nothing learnable to predict, so acceptance collapses (0.32 vs 0.52
on real prompts) and MTP-4 looks like a **26% REGRESSION**. On realistic coding
prompts the same config is a **46% GAIN**. Trusting the random-token bench would
have meant disabling MTP and losing ~46% throughput.

### reasoning_effort

* Works via `--default-chat-template-kwargs`, and is overridable **per request**
  with `chat_template_kwargs: {"reasoning_effort": "..."}`.
* Same prompt: low = 626 completion tokens, high = 929 (+48%).
* Hidden reasoning arrives in the message field **`reasoning`** (NOT
  `reasoning_content` -- that field is always empty here).
* Reasoning share is task-dependent: ~60% of output tokens on a multi-step word
  problem, but only ~12% on short coding tasks. Do not assume a single figure.
* Because effort inflates token count at a fixed tok/s ceiling, prefer leaving
  the server default low/medium and letting clients opt in per request.

### Bench harness gotchas (both bit me)

1. With spec decode, vLLM packs several accepted tokens into ONE SSE chunk.
   Counting chunks undercounts tokens ~3x. Use `stream_options.include_usage`.
2. A bench script running on the HOST cannot read paths that exist only inside
   the vLLM container (`/usr/local/lib/python3.12/dist-packages/vllm`). It
   silently produced 34-token "16K" prompts. bench_real16k.py now hard-fails if
   the gathered context is short.

### Agentic benchmarking (Terminal-Bench / SWE-bench) -- setup

Harbor (terminal-bench 2.x+) installed: `uv tool install harbor` -> harbor 0.22.0.
Datasets: `terminal-bench/terminal-bench-2-1` (89), `swe-bench/swe-bench-verified` (500).
Agents include `claude-code` and `codex`, so the real client stack is testable.

Networking: vLLM binds 127.0.0.1, which task containers cannot reach. Added a
second publish on the docker0 gateway `-p 172.17.0.1:8000:8000`; containers on
any docker network reach it, and the port stays off 0.0.0.0 (not exposed to VPC).
Verified: container->host HTTP 200.

Files: /opt/dlami/nvme/agentbench/{llm.env,run_tbench.sh},
       /opt/dlami/nvme/{bench_real.py,bench_real16k.py,spec_accept.sh}

## 2026-09-08: PRODUCTION CRASH found by Terminal-Bench (not by any micro-bench)

**Symptom:** after ~45 min of real agentic load the whole engine died:

    torch.OutOfMemoryError: Tried to allocate 518.00 MiB (all 4 workers, 06:24:47)
    ... 5 minutes later ...
    TimeoutError: RPC call to sample_tokens timed out.   <- downstream symptom
    EngineDeadError -> container Exited(0), every in-flight request 500s

**Root cause:** CUDA OOM during PREFILL of an 88,881-token agentic context.
From the scheduler dump at the crash:

    prompt_token_ids_len=88881, max_tokens=901839
    GPU 1: 131.44 MiB free, 902.22 MiB "reserved but unallocated" (fragmentation)

Three compounding causes:
1. **Long accumulated context.** Agent sessions grow; 89K prompts are normal.
   Every micro-bench here used FIXED short prompts (50 tok, or 16K), so none of
   them could ever hit this. Hours of clean micro-benchmarks proved nothing.
2. **LiteLLM asked for max_tokens=901839** = its fallback context limit
   (1,000,000, because `openai/glm-5-3-flash` is not in its model map) minus the
   prompt. Log line: "Failed to retrieve model info ... Using fallback context
   limit: 1000000". Our server max_model_len is 990,720 -- a real mismatch.
3. **gpu-memory-utilization 0.95 + fragmentation** left only 131 MiB free, so a
   518 MiB activation allocation for the prefill chunk had nowhere to go.

**Mitigations applied:**

    --gpu-memory-utilization 0.90        (was 0.95: leaves ~9.5 GiB/GPU headroom
                                          for transient prefill activations)
    -e PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True
                                         (reclaims the 902 MiB fragmented pool;
                                          allowed now -- vLLM only rejects this
                                          when a KV connector is configured, and
                                          MTP already precludes the offloader)
    --max-num-batched-tokens 4096        (was 8192: halves the prefill chunk, so
                                          halves peak activation memory)

**Still open / recommended:**
* Pin the context window client-side so LiteLLM stops guessing 1,000,000.
* This is a SINGLE SHARED ENGINE: one oversized prefill takes down all users at
  once. Long-context serving needs headroom, not maximum utilisation.
* Consider a reverse-proxy guard rejecting prompts near max_model_len rather
  than letting them OOM the engine.

**Lesson:** fixed-length synthetic benchmarks cannot find context-growth bugs.
Agentic benchmarks (Terminal-Bench / SWE-bench) are not just a quality check --
they are the only load generator here that exercises realistic context growth,
tool-calling, and multi-turn sessions.

## 2026-09-08: adversarial config audit (14 agents, 7 findings confirmed)

### [MED->HIGH VALUE] 4.92 GiB/GPU wasted in the sparse-indexer K-gather workspace
`models/glm5next/nvidia/attention.py:302`
    self.max_total_seq_len = get_max_prefill_buffer_size(vllm_config)   # = max_model_len * 40
At --max-model-len 1000000 that is 40,000,000 x 132 B = **4.92 GiB per GPU**, allocated in
full on every worker regardless of actual request length -- LARGER than the whole 6.52 GiB KV
cache, and the reason each GPU sits at ~95,437/97,887 MiB with only ~1.8 GiB free.

There is an in-tree precedent that glm5next simply omits --
`models/deepseek_v4/attention.py:776`:
    self.max_total_seq_len = get_max_prefill_buffer_size(vllm_config) // self.compress_ratio
Adding the analogous `// self.index_kpool` (index_kpool=4) should reclaim ~3.7 GiB/GPU.
That is the headroom for: a bigger KV pool, MTP-5, or simply never repeating the prefill OOM.
DO NOT instead lower --max-model-len: that 400s LiteLLM requests (it assumes 1,000,000) and
reverses a deliberate choice. -> candidate patch v13, test carefully (correctness first).

### [IMPORTANT] MTP acceptance is HALVED at the real client temperature
bench_real.py sends temperature=0.0. Real clients get vLLMs default **temperature=1.0**

## 2026-09-08: adversarial config audit (14 agents, 7 findings confirmed after refutation)

### [HIGH VALUE] 4.92 GiB/GPU wasted in the sparse-indexer K-gather workspace
models/glm5next/nvidia/attention.py:302

    self.max_total_seq_len = get_max_prefill_buffer_size(vllm_config)   # = max_model_len * 40

At --max-model-len 1000000 that is 40,000,000 x 132 B = **4.92 GiB per GPU**, allocated in
full on every worker regardless of actual request length -- LARGER than the entire 6.52 GiB
KV cache, and the reason each GPU sits at ~95,437/97,887 MiB with only ~1.8 GiB free.

There is an in-tree precedent that glm5next simply omits --
models/deepseek_v4/attention.py:776 already does:

    self.max_total_seq_len = get_max_prefill_buffer_size(vllm_config) // self.compress_ratio

Adding the analogous "// self.index_kpool" (index_kpool=4) should reclaim ~3.7 GiB/GPU.
That is headroom for a bigger KV pool, MTP-5, or simply never repeating the prefill OOM.
DO NOT instead lower --max-model-len: that 400s LiteLLM requests (it assumes 1,000,000)
and reverses a deliberate choice. -> candidate patch v13; verify correctness first.

### [IMPORTANT] MTP acceptance is HALVED at the temperature real clients actually use
bench_real.py sends temperature=0.0. Real clients get vLLM's default temperature=1.0
(from the model's generation_config.json: temperature 1.0, top_p 0.95).
draft_sample_method is greedy, so the draft distribution is one-hot and the acceptance test
degenerates to the target's probability mass on the drafter's argmax.

  * temperature 0 (my bench):      acceptance 0.52,  3.06 accepted/step
  * temperature 1 (live agentic):  acceptance 0.275, 2.10 accepted/step

So "+46% from MTP-4" is an UPPER BOUND, not the production number. MTP still wins
(2.10 > 1.0 tokens per step) but by considerably less.
LESSON: always benchmark at the temperature clients will actually send.

### [HIGH] No restart supervision anywhere, and a zombie container defeats the naive fix
docker RestartPolicy is {"Name":"no"}; no systemd unit for vllm/glm exists; no cron;
no watchdog. On engine death vLLM sets uvicorn should_exit and PID 1 exits **0** -- so
Restart=on-failure would never fire; Restart=always is required.

This box has ALREADY hit the failure that breaks a naive supervisor:

    03:26:17 dockerd: cannot remove container "vllm_engine_sm120": PID 39397 is zombie
                      and can not be killed. Use the --init option when creating containers
    03:26:30 dockerd: Bind for 127.0.0.1:8000 failed: port is already allocated

=> the launch command MUST add --init, or a stuck container holds port 8000 and no
supervisor can recover. The unit must be ordered After/Requires=model-nvme-sync.service and
gated on ConditionPathExists=/opt/dlami/nvme/glm-5-3-flash/config.json, because
/opt/dlami/nvme is EPHEMERAL and a docker restart policy fires before the mount+rsync.
Run docker in the FOREGROUND (drop -d) or systemd never observes the container dying.

### [MED] A worker exception on a non-output TP rank is never propagated -> 300 s hang
WorkerProc.worker_busy_loop calls handle_output(e) only when
"output_rank is None or self.rank == output_rank". At 06:24:47 rank 0 survived while ranks
1/2/3 raised, so nothing was ever written to the queue rank 0 was reading -- hence the
5-minute gap between the real OOM (06:24:47) and "RPC call to sample_tokens timed out"
(06:29:47).
Mitigation: -e VLLM_EXECUTE_MODEL_TIMEOUT_SECONDS=120 (NOT 60 -- this build JIT-compiles
kernels inside execute_model after startup; jit_monitor fired 6x after "startup complete",
including BuildPrefillChunkMetadataKernel at the moment of the crash).
Ship only together with a restart policy, or it merely fails faster.

### [MED] reasoning_effort: anything not in {low, high} silently becomes Max
chat_template.jinja line 2:

    reasoning_effort if reasoning_effort is defined and reasoning_effort in ['low','high']
    else 'max'

* "max" is therefore the DEFAULT, and --default-chat-template-kwargs high is a step DOWN.
* Codex CLI defaults to model_reasoning_effort="medium" -> falls through to Max, so a user
  lowering effort to cut latency silently gets the MOST expensive setting.
* reasoning_effort="none" / enable_thinking=false desyncs the reasoning parser from the
  template: the model still thinks, but the parser classifies reasoning as content, so raw
  chain-of-thought is returned as the answer with a literal close-think tag in the middle.

Fix: patch the host-side chat_template.jinja (writable; read-only only inside the container)
with an explicit monotonic map none/minimal/low->low, medium/high->high, xhigh/max->max,
and honour enable_thinking by emitting an empty think block.

### [LOW] --max-num-batched-tokens 4096 effectively floors to 2304
mamba_cache_mode=align forces block-aligned chunk ends and block_size is 2304, so every
prefill chunk is 2304, not 4096 (43.75% of the budget unusable). The 8192->4096 OOM fix
tripled the step count for long prefills (6912 -> 2304 per step). If changing it, 4864 is
the correct minimum for 2 blocks per chunk -- but that doubles peak prefill activation,
which is the exact axis of the OOM just fixed. Not worth it now.

## 2026-09-08: Expert parallelism -- tested, NOT a win

    --enable-expert-parallel  ->  [EP Rank 0/4] 72/288 experts local per rank

| config                          | c=6   | c=12  | draft acc | acc/step |
|---------------------------------|-------|-------|-----------|----------|
| TP baseline (effort=high, T=0)  | 333.2 | 436.7 | 0.515     | 3.06     |
| EP          (effort=max,  T=0)  | 290.7 | 428.1 | 0.461     | 2.84     |
| EP          (effort=max,  T=1)  | 200.1 | 250.6 | 0.439     | 2.75     |

Roughly neutral at c=12, ~13% WORSE at c=6. The hypothesis was that with 8/288 expert
sparsity an all-to-all dispatch/combine would move far less data than the dense TP
all-reduce on this PCIe-only (no NVLink) box. It does not pay off at these batch sizes:
with only 12 sequences the all-to-all is latency-bound, not bandwidth-bound, so replacing
one collective with another buys nothing and costs expert-routing overhead.
NOTE a confound: EP ran at effort=max, the TP baseline at effort=high. A matched TP-max
baseline is being measured; the c=6 gap is large enough that EP is unlikely to win.

### Temperature matters enormously and must always be reported
Same EP config: c=12 gives 428.1 tok/s at temp 0 but 250.6 tok/s at temp 1.0 (-41%).
Clients get temp 1.0 by default (generation_config.json). ALWAYS quote the temp-1 number
as the production figure; temp-0 numbers are a ceiling.

## 2026-09-08: LMCache -- DEFINITIVE NO for this model

Not "unsupported" -- it fails SILENTLY, which is worse. Mechanism, confirmed by reading
LMCache HEAD (21a5db10f, committed 2026-09-08) and vLLM source:

* vLLM's `KpoolTailManager` allocates EXACTLY ONE block per request and never grows
  (`get_num_blocks_to_allocate` -> max(1 - len(req_blocks), 0);
   `KpoolTailSpec.max_num_blocks_per_req` -> 1).
* `LMCacheMPRequestMetadata.GetStoreMetadata` takes
  `allocated_tokens = min over ALL engine groups of (num_allocated_blocks * tokens_per_block)`.
  The kpool tail group pins that at 1 x 4 = **4 tokens** for every request, any length.
* `num_chunks = (4 - 0) // 2304 = 0`  ->  GetStoreMetadata returns **None**.

=> NO store request is ever emitted. No error, no warning, no log line. The cache
registers fine and sits at a permanent 0% hit rate. Retrieve is dead by consequence.
This is exactly failure mode 3 of vllm#54414 (OPEN, filed 2026-08-30): "single problematic
groups collapsing the hit window to zero across the entire model".

Escape routes checked and all closed:
* LMCache HEAD greps 0 for kpool / tail_cache / participates_in_prefix_caching, and 0 for
  the newer upstream name `prefix_cacheable` too.
* All 9 GLM-5.x branches on the community fork local-inference-lab/LMCache: 0 hits.
* No config flag excludes a group (`config.py` has zero occurrences of "group";
  `EXCLUDED_ENGINE_GROUP` keys off absent layers, not spec class, and is not user-settable).
* The non-GPU transfer path rejects multi-group transfers outright, so a remote backend is
  not an alternative route to restart-survival.
* LMCache DOES ship validated recipes for other DSA multi-group models (DeepSeek-V4-Flash
  with a 4-token group, MTP validated; GLM-5.1/5.2). The discriminator is not block size
  4 -- it is that KpoolTail's block COUNT is pinned at 1 and never grows with sequence
  length, which no other supported group does. GLM-5.3-Flash is absent from the recipe list.

**Recommendation: do not pursue LMCache.** The honest alternative for restart-survival is
unglamorous: keep MTP, add supervision so the process rarely dies, accept a cold cache on
the rare restart. Prefix cache re-warms to ~55-74% within an hour of real use.

## 2026-09-08: temperature / top_p -- CORRECTION to an earlier claim

I earlier reported temperature as "the single largest speed factor (+41-73%)". **That was
wrong.** It was a RUN-ORDER artifact: ep_ab.sh ran temp 1.0 FIRST against a cold prefix
cache and temp 0.0 SECOND against a warm one. Same config, same temp, c=12: wall 74.1 s
in that run vs 45.7 s in the clean sweep.

Clean sweep, c=12, identical cache conditions (/opt/dlami/nvme/temp-sweep-c12.csv):

| temp | tok/s | accepted/step |
|------|-------|---------------|
| 0.0  | 432.9 | 2.90 |
| 0.2  | 435.5 | 2.92 |
| 0.4  | 427.0 | 2.88 |
| 0.6  | 422.9 | 2.82 |
| 0.8  | 414.4 | 2.76 |
| 1.0  | 403.3 | 2.69 |

**Temperature is worth ~7%, not 41-73%.** Throughput (-7%) tracks accepted/step (-7%)
exactly, so the acceptance mechanism is right; only my magnitude was wrong.

top_p is NOT the cause either. temp 1.0, c=12: top_p 1.0 -> 397.7, 0.95 -> 400.3,
0.8 -> 423.0. And temp 0.0 + top_p 1.0 -> 431.9 == temp 0.0 default 432.9.

**THE REAL LEVER IS PREFIX CACHE WARMTH: cold 249 -> warm 403 tok/s at c=12 (+62%)**,
larger than every flag tested today. Already enabled; real agent sessions hit 55-74%.
=> ALWAYS run a discarded warm-up before any A/B on this box (bench_cfg.sh does this).

### Verified mechanism if a server-side default is ever wanted (it is NOT needed)
* `--generation-config vllm` is a NO-OP for temperature: vLLM's own default is also 1.0
  (sampling_params.py:252). It only discards the model's top_p 0.95.
* The real knob is `--override-generation-config '{"temperature":0.0}'` (or the dotted
  form `--override-generation-config.temperature 0.0`). Merged at config/model.py:1691-1705,
  whitelist [repetition_penalty, temperature, top_k, top_p, min_p, max_new_tokens].
* It covers ALL generate endpoints incl. **/v1/messages** -- `AnthropicServingMessages`
  subclasses `OpenAIServingChat` and its `temperature` field defaults to None, not 1.0.
* A client-sent temperature always beats the server default. Verified empirically against
  a mock server: **Claude Code 2.1.263 sends NO temperature; Codex 0.153.0 sends none
  either** -- so a server default WOULD take effect for both.
* Exactly 0.0 is required for greedy; any value in (0, 0.01) is clamped UP to 0.01 and
  still takes the random-sampling path (sampling_params.py:474-482, 519-523).
* Requires a restart (default_sampling_params is computed once in each handler __init__).

### DECISION: do not change temperature or top_p.
Worth ~7%, and every official source (z.ai docs, generation_config.json, the vLLM recipe)
recommends temperature 1.0. The official Terminal-Bench 2.1 84.3% was measured at
temperature 1.0. Not worth an unmeasured quality risk for 20 engineers.

### Operational detail worth propagating to the team config
**Codex 0.153.0 talks to `/v1/responses`, NOT `/v1/chat/completions`** -- `wire_api = "chat"`
has been removed. Claude Code uses `/v1/messages?beta=true`. Both are served natively by
this vLLM build (confirmed in /openapi.json), so no proxy is needed for either.

## 2026-09-09: hosting layer live — cost, context window, canary PASS

### Canary: metrics-only policy VERIFIED (50 runs)
50 requests, each with a unique token in BOTH a message body and a tool-call
argument, then a full scan of ClickHouse `events_full` and all 483 MinIO objects.

    canaries sent            50
    clickhouse leaks          0     (400/400 scanned rows carried the marker)
    minio leaks               0     (38.5 MB across 483 objects)
    VERDICT                 PASS

Proof it is not a false clean: 51 `"note"` tool spans and 1,022 `glm-5-3-flash`
references ARE present in the blobs, and `redacted-by-litellm` appears 2,032
times — so the requests reached the store, the search worked, and the content
was removed. Preserved: `llm.token_count` (1,741), `litellm.key_alias` (480).

Gotcha: `mc cat` emits no trailing newline, so concatenating 483 objects makes
ONE 38 MB line. `grep -c` then reports 1 (matching lines), not the match count.
Use `grep -o ... | wc -l`. This is the 4th false-zero of this deployment; the
others were awk missing from the chainguard image, querying `observations`
(empty in v4) instead of `events_full`, and case-sensitivity on the marker.

### Cost tracking: root cause was the PRICE MAP, not the config keys
LiteLLM prices a request by looking the model up in `litellm.model_cost`. A
self-hosted model is absent from that catalogue, so **cost silently records $0
no matter what `input_cost_per_token` is set in the config** — no error, no warning.

Proven in-process inside the container:

    completion_cost(..., custom_cost_per_token={...})  -> 0.0009583015  (correct)
    'hosted_vllm/glm-5-3-flash' in litellm.model_cost  -> False          (the bug)
    after litellm.register_model(...)                  -> 0.0009583015   (fixed)

Fix: extract the bundled catalogue from the image (3,408 models), add our model
(3,410), mount it over the original, set `LITELLM_LOCAL_MODEL_COST_MAP=True`.
Survives restarts because it is a volume mount. Do NOT ship a one-entry map:
LiteLLM enforces a minimum model count on the catalogue.

Rates (amortised infra, g7e.24xlarge $25/hr = **$18,000/month** at 24x7, 80% duty):

    input   $0.6845 / 1M      output  $2.7380 / 1M      cache-read $0.0685 / 1M

Output weighted 4x input (decode occupies the GPU per token; prefill is batched
and ~47% cache-served). Historical rows backfilled at a blended rate — $16.80
across 578 calls / 40.8M prompt tokens. Backup table
`LiteLLM_SpendLogs_backup_prebackfill` (661 rows) if it needs reverting.

### Langfuse computes cost SEPARATELY from LiteLLM
Langfuse inherits `total_cost` from what LiteLLM sends; it does not recompute.
If a Langfuse model definition is added, its usage types must be
`input` / `output` / `output_reasoning_tokens` — and note `output` EXCLUDES
reasoning (`total = input + output + output_reasoning_tokens`), so reasoning
must be priced at the output rate or most generation cost goes uncounted.
Observed one request with 129 reasoning tokens against 6 content tokens.
Never price `total` as well — it double-counts.

### Claude Code context window: was silently 200K
Claude Code assumes **200,000 tokens for model IDs it does not recognise**, so
every session was compacting at 200K against a 512K server — 62% of the context
wasted. Fix is `CLAUDE_CODE_MAX_CONTEXT_TOKENS=524288`.

Budget chosen so an over-limit request is unreachable:

    CLAUDE_CODE_AUTO_COMPACT_WINDOW  409,600
    CLAUDE_CODE_MAX_OUTPUT_TOKENS     65,536
                                     -------
                                     475,136  <  524,288

This matters because vLLM rejects `prompt + max_tokens > 524288`, LiteLLM
surfaces that as a **500**, and Claude Code **retries 500s up to 10 times** — so
one doomed request becomes eleven. Server-side fix (map it to a 4xx) still open.

Also: `/v1/messages/count_tokens` is ACCURATE — it is forwarded natively to vLLM
thanks to the `supported_endpoints` opt-in, and returns exactly what the model
reports (2012 vs 2012 on a code-heavy prompt). Do NOT 404 it; that would force a
fallback to less precise accounting.

### Reboot recovery: validated on a real reboot
Boot 01:59:33 -> serving 02:26:31. **27 minutes, zero human intervention.**
Ephemeral volume reformatted, 306 GiB re-mirrored, vLLM WAITED for its weights
(queued, not crash-looping) then started itself, all 11 stack containers
returned. Previous reboot: 6+ hours down until a human noticed.

### Operational hazard: never edit ~/.claude/settings.json for this
A subagent wrote an `env` block with `ANTHROPIC_BASE_URL` + a placeholder key
into the user's GLOBAL `~/.claude/settings.json`. That file applies to EVERY
Claude Code session, so all normal Anthropic work started returning
`401 LiteLLM Virtual Key`. Use a wrapper script (`access/claude-sh`) that scopes
the override to one process. The team docs previously recommended the settings.json
approach and have been corrected.

## 2026-09-09: server default reasoning_effort MAX -> HIGH (auto mode fix)

### Symptom
`glm-5-3-flash is temporarily unavailable (timed out), so auto mode cannot
determine the safety of Write`. Claude Code's auto-mode safety classifier could
not get a verdict, so Write actions were blocked.

### Root cause
Only reproduces in a `claude-sh` session, because `ANTHROPIC_BASE_URL` routes
EVERY call to this box -- including auxiliary calls like the safety classifier.
Those ask a one-word question with a small token budget. At
`reasoning_effort=max` the model does not finish reasoning inside that budget,
so it returns `stop_reason=max_tokens` with **zero content**.

Measured, identical prompt, 200-token budget, direct to vLLM:

    effort=low   ->  67 tokens   stop=end_turn   answered=YES
    effort=high  ->  17 tokens   stop=end_turn   answered=YES
    effort=max   -> 200 tokens   stop=max_tokens answered=NO     <-- the bug

`max` is the model's own default (the chat template maps anything outside
['low','high'] to 'max'), which is why removing --default-chat-template-kwargs
produced it.

### Fix
    --default-chat-template-kwargs '{"reasoning_effort":"high"}'

added to /etc/systemd/system/vllm-glm.service. Verified after restart:

    classifier call, 200-token budget : 94 tokens, end_turn, "SAFE"      (was: no answer)
    normal call, 2000-token budget    : 364 tokens, 265 chars reasoning
                                        + 866 chars answer, end_turn     (still reasons deeply)

So `high` fixes short calls without flattening long ones.

### Dead end worth recording: extra_body does NOT reach /v1/messages
A `glm-5-3-flash-fast` deployment pinning `chat_template_kwargs.reasoning_effort:
low` via `litellm_params.extra_body` works on **/v1/chat/completions**
(14 tokens -> "UNSAFE") but is IGNORED on **/v1/messages**, because that route
uses the native passthrough (OpenAILikeAnthropicMessagesConfig) which forwards
the client payload unchanged and does not merge deployment-level extra_body.
Claude Code uses /v1/messages, so per-deployment effort is not a usable lever
for it -- the server default is. The fast deployment is left in place; it is
useful for any OpenAI-route caller that wants terse answers.

Related: `litellm_settings.drop_params: true` strips a client-sent
`chat_template_kwargs` before it reaches vLLM. Proven by sending the same body
direct to :8001 (works) vs through the proxy (dropped).

### Also: `docker compose up -d` does NOT reload a changed mounted config
LiteLLM ran a stale config for hours -- /model/info still listed a diagnostic
model entry that had been deleted from litellm-config.yaml. Compose only
recreates a container when its SPEC changes; editing a bind-mounted file is
invisible to it. Use `docker compose restart <svc>` (or `up -d --force-recreate`)
after editing litellm-config.yaml, prometheus.yml, nginx.conf, etc.

### Restart hazard fixed: wait for VRAM before starting
`docker stop -t 60` returns before the driver has reclaimed CUDA memory, so the
replacement engine can start while the old one still holds ~90 GiB/GPU.
Observed at 05:03:

    expandable_segments: memory mapping failed with OOM on device 0 while
    trying to map 20971520 bytes (free: 5701632, total: 101975851008)

5.7 MB free on a 97 GiB card. That start survived only because the allocator
retried. Added `ExecStartPre=/usr/local/bin/wait-for-vram.sh`, which polls
nvidia-smi until every GPU is under 2000 MiB (or 180s), then PROCEEDS rather
than failing -- failing would cost a RestartSec penalty plus a full re-attempt
on an already-slow recovery. Exits 0 on every non-fatal path so it can never
wedge the unit. A failed nvidia-smi query counts as "not drained" and retries,
because the driver often cannot answer mid-teardown.

## 2026-09-17: DeepSeek-V4.1-Flash reasoning_effort — four levels, and the 400 two of them cause

### The levels

`vllm/tokenizers/deepseek_v41_encoding.py` in `vllm/vllm-openai:deepseekv41-flash-0909`:

    REASONING_EFFORT_MAPPINGS = {"low": 25, "high": 50, "xhigh": 75, "max": 100}
    DEFAULT_REASONING_EFFORT = "high"

The level is not a prompt style, it is a **number rendered into the prompt**:

    Reasoning Effort: 50 (range 1-100, the higher the value, the more thorough the reasoning)

So `reasoning_effort` also takes **any integer 1-100**, and every level costs the
same 26 prompt tokens (83 vs 57 on a fixed probe: the budget is one token at every
value). `"none"` switches thinking off entirely rather than setting a budget.

**The checkpoint's own `encoding/encoding.py` disagrees with the server**: it maps
low=50, high=75, max=100 and has no `xhigh`. The model card's numbers are therefore
NOT the served ones — vLLM vendors its own table and shifts every name down a notch.
Read `deepseek_v41_encoding.py`, not the checkpoint, when reasoning about budgets.
(vLLM also ships a `deepseek_v4` tokenizer whose table is different again and whose
levels are prose, not numbers. `renderers/registry.py` maps `deepseek_v41` to the v4
*renderer*, which is what makes that file look authoritative. It is not: the
*tokenizer* resolves to `deepseek_v41.py`. Confirmed by the error text at runtime.)

### Measured cost of a level

Same coding prompt, 3 reps, through the live p5. DSpark speculative decoding uses
probabilistic draft sampling, so **temperature 0 is not reproducible** — n=1 cannot
separate adjacent levels, and the first ladder I ran showed `low` above `high`.

| effort | budget | completion tokens (mean of 3) | latency |
|---|---|---|---|
| `none` | thinking off | 533 | 1.8 s |
| `low` | 25 | 1,054 | 3.8 s |
| `high` (default) | 50 | 1,276 | 4.5 s |
| `xhigh` | 75 | 4,010 | 13.9 s |
| `max` | 100 | 4,180 | 13.9 s |

The cliff is `high` -> `xhigh`: 3.1x the output tokens and 3.1x the latency. `xhigh`
and `max` are indistinguishable on this prompt. `low` vs `high` is inside the
variance. Output tokens are the scarce resource at the ~8-session concurrency knee,
so defaulting to `xhigh` would cost roughly two thirds of the fleet's concurrency.

No `--default-chat-template-kwargs` is needed: `high` is already the server default.
This is the opposite of GLM-5.3, where the default was `max` and we stepped it down.

### The 400, and why it is a default-configuration failure

Anything outside {none, low, high, xhigh, max, int 1-100} is rejected:

    400 DeepSeek V4.1 reasoning_effort must be low, high, xhigh, max,
        or an integer within [1, 100] in chat_template_kwargs

LiteLLM's proxy accepts the wider OpenAI vocabulary, so `minimal` and `medium` pass
validation and then fail at the engine — before any inference. **Codex CLI defaults
`model_reasoning_effort="medium"`; Cursor sends `medium` too.** TWO of these landed
on /v1/chat/completions, at **2026-09-16 10:15:57 and 10:15:58 UTC**, both from one
team key.

(Corrected 2026-09-17: first recorded as "four, on 2026-09-17 around 10:15". Both
halves wrong, and both came from reading `docker logs` instead of the spend table.
The container logs each failure TWICE -- once as the proxy exception, once in the
traceback -- so `grep -c` counted 4 lines for 2 requests; and those log lines carry
a bare `10:15:58` with no date, which reads as today when the `--since 48h` window
actually reaches back a day. `LiteLLM_SpendLogs` has one row per request with a
full timestamp and the sending key: count there, and use the container log only for
context around a row you already found.)

This is strictly better than the GLM-5.3 behaviour (an unrecognised effort silently
became `max`, the most expensive setting, and went unnoticed for a week) but it is
still a failure the caller cannot fix without knowing our model's private vocabulary.
Fixed at the proxy: `ops/box/litellm/clamp_reasoning_effort.py` translates to the
nearest valid level, ties upward — `minimal`->`low`, `medium`->`high`. `medium`
therefore behaves exactly like sending nothing. Unknown strings are left alone and
still 400, deliberately: silent rewriting is what hid GLM's `max` default.

### /v1/messages is NOT affected — verified, not assumed

LiteLLM's `hosted_vllm` chat transformation converts Anthropic `thinking` into an
effort through `reasoning_effort_from_thinking_budget()`, whose buckets are
>=4096 high, >=2048 **medium**, >=1024 low, else **minimal** — two of four invalid.
Claude Code's "think" is a 4000-token budget, which lands in the medium band, so the
obvious conclusion is that `think` 400s. **It does not.** Probed through the proxy:

    chat: effort=medium        400      messages: budget=4000    200
    chat: effort=minimal       400      messages: budget=10000   200
    chat: effort=low           200      messages: type=adaptive  200

`/v1/messages` routes natively to vLLM's own Anthropic endpoint, where `thinking` is
passed through and the bucketing never runs. The hook still pre-empts the conversion
on non-Anthropic call types (setting `reasoning_effort` ourselves takes the
`if "reasoning_effort" not in non_default_params` branch away), but that path is
insurance, not a live fix. The lesson is the usual one: read the code to find the
candidate, then send the request to find the truth.

### Consequence for the fleet

`fleet.canary.yaml` records that DeepSeek has no tested `fast_group` equivalent of
GLM's low-effort lane. It does now: `reasoning_effort: none` is 2.4x cheaper and
2.5x faster than the default lane, and unlike GLM's `enable_thinking=false` it does
NOT desync the reasoning parser (probe: `reasoning` empty, no stray `</think>` in
content, arithmetic correct).

## 2026-09-17: the Mooncake connector killed the engine, and a 300 s cooldown tripled the outage

### What the logs actually say

    vllm/distributed/kv_transfer/kv_connector/v1/mooncake/store/scheduler.py:433
      in _apply_current_save_block_ids
        assert block_ids is not None
    AssertionError: Missing current block table for store request
                    chatcmpl-8567da86fb099d1f-92d2c87b

EngineCore raised it at 04:33:19, the API server caught `EngineDeadError` and shut
itself down **gracefully** -- so the container exited with code **0** and
`docker inspect` showed `ExitCode=0 OOMKilled=false RestartCount=0`. Everything
cheap to look at said "clean stop". It was a crash. Do not conclude anything from
a vLLM container's exit code: a dead engine core produces a tidy exit 0.

Two more traps in reading this one:
* `systemctl status vllm-worker@...` said `inactive (dead)`, `NRestarts=0`. The
  box runs `vllm-glm-worker@` -- the repo's rename to `vllm-worker@` has not
  shipped. A wrong unit name reports a healthy-looking absence, not an error.
* The unit logged `Control process exited, code=exited, status=1/FAILURE` AFTER
  the container was already gone. That is ExecStop reacting to a container that
  had died, not the cause.

### Why it fired

`_apply_current_save_block_ids` demands a live block table for every pending save.
The lines directly above it handle the request that finishes while its save is
still in flight -- `_finished_partial_tail_metas`, whose blocks "were pinned when
they were registered, so they remain valid after request cleanup". This request
came through the NORMAL path with its block table already freed. It is a race
between freeing a request and draining its save metadata, which is the shape a
client disconnecting mid-stream produces -- and Claude Code and Codex cancel
streams constantly.

**Once in ~20 h of production traffic.** Rare, not steady -- but at that rate,
roughly daily. Disabling Mooncake would trade a daily 6-minute reload for
permanently losing the 1.2 TB KV tier, which is the wrong trade; the fix is
upstream. Trace and request id above are enough to file it.

### The cooldown was the bigger half of the outage

The engine was down 04:33:19 -> 04:40:49, about 7 minutes: 30 s of `RestartSec`
plus a ~6 min weight load. **The endpoint was down until 04:45:56** -- five
minutes longer than the thing it fronts.

Every request arriving during the weight load hit the worker nginx's 502, and
`BadGatewayErrorAllowedFails: 0` re-armed a 300 s cooldown on each one. The last
502 therefore started a 5-minute clock that began AFTER the engine was already
healthy, and the proxy went on answering

    No deployments available for selected model, Try again in 300 seconds.
    cooldown_list=['ds-p5-usw1']

to a model that was serving fine. Clearing it needs a LiteLLM restart; waiting it
out needs 300 s of no traffic, which a 20-person team does not provide.

**A cooldown means "route elsewhere". With one deployment there is no elsewhere,**
so it can only convert a recovering engine into a blackout. Set to 10 s while this
is the only worker; raise it back to 300 the moment a second one exists, when
having somewhere to route makes a long cooldown correct again.

This is the cost of the deferred `fallbacks` entry, quantified: with a single box,
every engine fault is a total outage, and the router's fleet-shaped defaults make
it longer than it needs to be.

## 2026-09-18: images served, and reasoning_effort=low degrades vision

### Enabling images cost nothing measurable

`--language-model-only` was never a weight exclusion (see the 09-17 correction);
it set every multimodal limit to 0. Replacing it with
`--limit-mm-per-prompt '{"image":4}'`:

| per GPU | text-only | images |
|---|---|---|
| consumed (weights + non-torch) | 52.87 GiB | 52.77 GiB |
| peak activation | 4.56 GiB | 4.61 GiB |
| KV in use | 15.42 GiB | 15.46 GiB |
| KV pool | 7,221,670 / 13.77x | **7,242,069 / 13.81x** |

Attention backends IDENTICAL across both boots (FLASHMLA for the language model,
FLASH_ATTN for vit and MMEncoder, MARLIN Mxfp4 MoE), so the mm_prefix risk did
not materialise. 480K needle test after the switch: 479,931 tokens in 40.0 s =
12,012 tok/s against a 12,023 baseline, needle recalled exactly.

### The cap is on the PROMPT, so it is really a cap on the session

`--limit-mm-per-prompt` counts images in the whole prompt, and Claude Code
resends the entire conversation every turn. Images therefore accumulate: the
fifth screenshot in a session fails on a limit that reads as "per message".
Raising the engine limit postpones this; it cannot remove it.

`ops/box/litellm/cap_images.py` trims at the proxy instead -- newest N kept,
older ones replaced by a marker -- so the request always succeeds. IMAGE_CAP must
be <= the engine's limit or the engine rejects what the proxy allowed.

### [HIGH] reasoning_effort=low measurably degrades vision

Same payload, same question, only the effort differs:

    default (high)  "What colour is the LAST image shown?"  -> "Green"   correct
    effort low      same question, same images              -> "Black"   wrong

Reproduced across several arms. Low effort is a legitimate speed/cost lever for
text -- 1,054 vs 1,276 output tokens on a coding prompt -- but it should NOT be
used for image questions. Worth telling anyone who sets it globally.

### Two probe bugs that made a working pipeline look broken

Both of these produced confident "the model cannot see images" evidence while
the pixels were arriving perfectly. Recorded because the failure mode is
seductive:

1. **max_tokens too small.** 200 tokens with default effort: the thinking block
   consumed the budget, one arm returned EMPTY content and others returned
   degenerate answers. This is the exact trap our own team docs warn about.
2. **Exact colour-name assertions on saturated hues.** Pure cyan (0,255,255)
   reads as "Blue" on its own; magenta (255,0,255) as "Purple". An exact-match
   test fails on vocabulary, not perception. With four distinct colours and no
   trimming the model returns "blue, yellow, magenta, cyan" exactly -- so the
   right assertion is on ORDER and identity, not on the colour word.

The trim itself was verified by sending six distinct colours with a cap of 4:
the model reports the newest ones and never the two oldest.

## 2026-09-21: Codex has never worked against DeepSeek-V4.1, and the proxy cannot fix it

Reported as one bad request — `39bc68eb-157d-4d7d-a4c1-647de78abb8c`, key
`hieunt192`, 08:34:12 UTC:

    400 DeepSeek V4.1 supports text and image content only; got 'input_text'

It is not one bad request. `input_text` is how the **Responses API** spells a
text content part; `text` is the **Chat Completions** spelling. Codex 0.153.0
talks to `/v1/responses` only — `wire_api = "chat"` was removed upstream — so
every Codex turn carries `input_text`, and every Codex turn fails before any
inference happens. Every `/v1/responses` row in `LiteLLM_SpendLogs`:

| day | model | outcome |
|---|---|---|
| 2026-09-09 / 09-10 | `glm-5-3-flash` | 2 success (+31 failures while the box was down) |
| 2026-09-21 | `deepseek-v41-flash` | **2 attempts, 2 failures, 0 successes** |

The client path worked on GLM-5.3 and broke the day the model changed, five days
before anyone said so. `access/codex-sh` ships in the team bundle and its header
asserted this path worked natively; that line was written from reading LiteLLM's
provider table, never from a request.

### Where it breaks

vLLM's Responses endpoint flattens assistant, reasoning, tool-call and
tool-output items into chat messages
(`responses/utils.py::_construct_message_from_response_item`) and then ends with
a bare `return item`. A *user* item therefore keeps its original content parts,
which reach the model-specific tokenizer — whose accepted set is narrower than
vLLM's own generic parser:

    deepseek_v41.py        text, image_url, input_image, image_pil
    chat_utils.py          text, input_text, output_text, refusal, thinking,
      (MM_PARSER_MAP)      image_url, input_image, image_pil, audio, video, ...

`MM_PARSER_MAP` has mapped `input_text` since the Responses API landed. The
tokenizer was written against the older vocabulary and never caught up. This is
the same shape of defect as the `reasoning_effort` 400: a model-specific table
that is stricter than the generic one, failing a caller who sent something the
API documents as valid.

### The proxy cannot fix this one, and that is worth knowing

The reflex after `clamp_reasoning_effort.py` is another pre-call hook: rewrite
`input_text` → `text` and move on. It does not work. vLLM validates the request
body against the OpenAI TypedDicts **before** rendering, and
`ResponseInputTextParam.type` is `Literal["input_text"]`. Measured against the
live engine, the proxy can only choose which 400 the user receives:

    part type "input_text"   400  supports text and image content only
    part type "text"         400  240 validation errors ... should be 'input_text'
    content as a plain str   200  <- passes both layers

The third line is a real workaround — flatten a text-only part list into a
string — but it silently drops any image in a mixed list, so it trades a loud
failure for a quiet one. Rejected for the same reason unknown effort names are
still allowed to 400.

**The generalisable rule: a translation layer can only rewrite within the
vocabulary the next layer validates.** Two schemas in series means two chances
to be rejected, and the proxy sits before both.

### The fix, and the interim

`ops/box/patches/dsv41-0921/` widens one branch of `_normalize_messages` to
`("text", "input_text", "output_text")` and nothing else — unknown part types
still 400. 22 assertions, run inside the container against both copies of the
file. It needs an engine restart. Do NOT assume a nightly one will deliver it:
retargeting the EventBridge `p5-stop`/`p5-start` rules at the new instance is
still an open item on the cutover checklist, and it is not checkable from here
(no AWS credentials on this box). What IS measured is `uptime -s` = 03:35:59 UTC
on 09-21 — the provisioning boot, so this engine has not restarted since.
Schedule the restart together with the pending `IMAGE_CAP` 4 → 16 bump rather
than waiting for one to happen.

### The second 400, which the first one was hiding

Fixing `input_text` does not make Codex work. Behind it sits the bug
`clamp_reasoning_effort.py` was written for, on a shape that hook never looked
at. Codex sends `reasoning: {"effort": "medium", "summary": "auto"}`; the hook
handled `reasoning_effort` at the top level and inside `chat_template_kwargs`,
but not nested under `reasoning`. Measured against the engine with the content
problem sidestepped (plain-string content, so only the effort varies):

    reasoning.effort = medium    400 must be low, high, xhigh, max, or 1-100
    reasoning.effort = minimal   400 same
    reasoning.effort = high      200

vLLM maps `request.reasoning.effort` into the tokenizer's chat_template_kwargs,
so the responses path fails exactly like the chat path and needed exactly the
same translation. The hook now does all three shapes.

**This is the real lesson of the day, and it is not about DeepSeek.** Two bugs
sat on one code path, and the first one masked the second so completely that a
fix for it alone would have shipped, been announced, and failed on the next
request. The `input_text` 400 fires during prompt rendering; the effort 400
fires during prompt rendering too, just later in the same function. No amount of
staring at the first error reveals the second. What revealed it was replaying
the request shape the CLIENT actually sends rather than the minimal shape that
reproduces the reported error.

### The bridge was tested as an interim and rejected

`use_chat_completions_api: true` makes LiteLLM translate `/v1/responses` into a
chat completion (`_bridges_to_chat_completions`,
`litellm/responses/main.py:394`), so `input_text` never reaches the engine. It
works — verified non-streaming, streaming, and a full tool round trip
(`function_call` emitted, `function_call_output` fed back and answered), with
one fidelity loss measured by counting SSE event types:

    native   reasoning_text.delta x18          (live, incremental)
    bridge   reasoning_summary_text.delta x1   (one chunk, at the end)

It still does not work for Codex, because LiteLLM forwards the whole `reasoning`
object as `reasoning_effort` once it carries more than one key:

    reasoning={"effort":"high"}                  200
    reasoning={"effort":"high","summary":"auto"}  400 literal_error,
                                                     input: <dict of 2 items>

Codex always sends both. Making the bridge work would mean dropping the caller's
`summary` at the proxy — a second workaround stacked on the first, on the path
with worse reasoning fidelity. Rejected; the config carries the finding as a
comment so nobody re-derives it.

**The near-miss worth recording:** the bridge passed every probe until one was
shaped like a real client. Three green results — non-streaming, streaming,
tools — on payloads that were minimal rather than representative. The rule that
falls out: a verification is only as good as the resemblance between the probe
and the caller. Reproduce the envelope, not just the error.

### How this was found without touching production

Both the failure and the interim were reproduced inside the running LiteLLM
container with `/app/.venv/bin/python` and `litellm.aresponses(...)` — a separate
process against the live engine, no config change, no recreate. Worth repeating:
the proxy's own library is importable, so "would this setting work?" is a
question that can be answered before the change rather than after it.

## 2026-09-21: shipping a proxy change without interrupting anyone

The hook half of the Codex fix went out at 09:20–09:27 UTC while the endpoint was
serving 8–26 requests/minute. **Zero connection errors, zero 5xx, zero dropped
streams** — measured from `LiteLLM_SpendLogs`, not asserted. Every failure in the
window was a pre-existing class: `tientx5`'s 403s and my own two probes.

The owner's constraint was "I don't want the svc to be interrupted", and a
restart does not meet it. LiteLLM imports its callbacks at process start, so new
hook code needs the process re-executed: `docker compose restart litellm` is ~12 s
of 502s **and** every in-flight stream. A dropped SSE stream is a lost agentic
turn, not a retry — that is the cost that matters, and it does not show up in a
"how long was it down" number.

`nginx -s reload` removes it entirely: new connections go to new workers, old
workers finish what they are already serving. So: start a second LiteLLM, reload
onto it, rebuild the real one behind nginx's back, reload back, drain, remove.
Procedure and the exact commands: `ops/box/ZERO-DOWNTIME-LITELLM.md`.

### The two things that would have silently turned this back into a restart

1. **No drain wait.** `nginx -s reload` protects in-flight streams only while
   their upstream stays alive. Removing the old container immediately after the
   flip kills every connection the old workers are still draining — the reload
   buys nothing. Draining workers retitle themselves, so the wait is one line:
   `until [ "$(docker top llmstack_nginx | grep -c 'shutting down')" = 0 ]`. It
   is bounded by the longest open turn (`proxy_read_timeout 3600s`), so it can be
   minutes. It was 5 s on the day — but designing for 5 s is designing for luck.
2. **`--force-recreate` without `--no-deps`.** `up <service>` brings up its
   dependencies, and `--force-recreate` applies to everything it brings up — so
   it would have bounced `litellm-db` underneath the container that was serving
   live traffic at that moment. `--dry-run` prints the scope; run it first.

Neither is visible from a green result. Both were caught by review before
execution, which is the point: for a change with no error budget, the review is
cheaper than the incident.

### Also found

`nginx.conf` was **not tracked in the repo** — the single file enforcing the
metrics-only policy (it strips the client-supplied
`LiteLLM-Disable-Message-Redaction` header that would otherwise write raw prompts
into ClickHouse). It existed only on the box. Now `ops/box/nginx.conf`, verified
byte-identical to the live file after the deploy. That is the third
repo-vs-box drift found this week, after `prometheus.yml` and the `api_base` in
`litellm-config.yaml`; all three were files a rebuild would have silently got
wrong.

## 2026-09-22: the restart, and what it cost to arm the next one

The owner powered the box down at 11:38 UTC on 09-21 and started it again at
02:03:39 on 09-22. Not a spot interruption — a clean `poweroff` in the journal.

### Recovery was automatic, and the numbers are the planning numbers

    02:03:39  boot
    02:04:45  restore-engine: "checkpoint missing (instance store was wiped)"
    02:07:20  checkpoint restored in 155s (476G)      ~3.1 GB/s from S3
    02:07:25  engine unit active
    02:13:56  engine healthy after ~405s
    -------   10m15s power-on to serving

This was the **first production run of the `restore-engine.sh` rewrite**, and it
worked unattended — including the part that used to fail silently, where
`systemctl start` exits 0 because `ConditionPathExists` is unmet and nothing
reports a thing. Deriving the unit and its gate together is what made that
correct.

Cost of the window: **5 failed requests**, all one user at 02:01–02:03 who was
knocking before it was up. The 10 s cooldown meant no "No deployments available"
storm on top.

**Use 10 minutes as the power-cycle planning number**, and note the split: the
476 GB checkpoint restore is only 2.5 min of it. The weight load is the long
pole and is not something a faster disk fixes.

### The restart applied one pending change and missed another

`--limit-mm-per-prompt {"image":16}` took effect — it had been sitting in the
profile since 09-18 waiting for a restart. So the proxy's `IMAGE_CAP=4` became
the binding constraint, and the team silently lost 12 of the 16 images the box
could read.

The tokenizer patch missed the ride entirely, because the profile that mounts it
existed only in the repo. **A fix that is committed but not deployed is not a
fix**, and a free restart went past while it sat there. Both are now closed: the
patch file is staged on the box and the profile references it, so the next start
picks it up at zero cost.

### Bracket the limit, do not read it off the startup arg

Before raising `IMAGE_CAP` the engine's real limit was measured, straight at
vLLM, bypassing the proxy that trims:

    16 images -> 200 accepted
    17 images -> 400 "At most 16 image(s) may be provided in one prompt"

The startup log already said 16. Bracketing it costs one minute and answers a
different question: not "what was configured" but "what does it enforce". Then
`IMAGE_CAP` went to exactly 16 — equal is correct, not merely safe, because the
proxy should trim to precisely what the engine accepts and no less.

### Preflighting a bind mount that does not exist yet

A `PATCH_MOUNTS` entry naming a file the box does not have is a crash loop, not
an error: docker creates a **directory** at the source path and mounts it over
the module, and the unit is `Restart=always`. So the new profile was validated
three ways before it was written, none of them "it looks right":

1. **systemd's own `EnvironmentFile` parser**, via `systemd-run --property=`,
   because that is the parser the unit uses and a multi-line quoted value is
   exactly the kind of thing a different parser gets away with.
2. **bash `source`**, because this file is documented as being read by both.
3. **A real `docker run` with the real image**, asserting both mount targets are
   `-f` files and that the patched tokenizer imports.

That third check is the one that would have caught the crash loop, and it is the
same lesson as the Prometheus inode bug: **validate in the environment that will
run it, not in one that merely resembles it.**

### Second zero-downtime deploy, under real load

`IMAGE_CAP` 4 → 16 went out through `ops/box/ZERO-DOWNTIME-LITELLM.md` at
02:22–02:25 UTC, at **41–134 requests/minute** — several times yesterday's rate,
because the team was working. **Zero real errors**, counted from the spend table
across every minute of the window.

The drain wait earned its place this time: **63 seconds** on the first flip,
against 5 s yesterday. That is a real in-flight turn that would have been killed
by a teardown that did not wait. Yesterday's 5 s was luck, and building the wait
for the 5 s case would have quietly broken the 63 s one.

## 2026-09-22: the attribution charges ~1.9x the bill, and the prefix cache is why

Asked to re-derive pricing from recent usage. The rates are wrong by about 2x,
for two compounding reasons that both hide behind a formula that looks careful.

### The formula was right for a box that does not exist

    input  = $/h / (12,023 prefill tok/s * 3600)
    output = $/h / ( 2,567 decode  tok/s * 3600)

That is "a fully utilised hour reproduces the bill" — correct, and correct only
at saturation. Measured over 2026-09-21/22 with the windows matched:

    engine up   15.27 h  x  $20.23/h  =  $308.93 machine cost
    attributed                           $586.06     = 1.90x

### The prefix cache is invisible to pricing

The engine serves **50–91% of input tokens from the prefix cache** at near-zero
marginal cost. It reports `prompt_tokens_details.cached_tokens = 0` anyway —
checked across **27,702 requests and 2.5 billion input tokens, every one zero**.

So `cache_read_input_token_cost` is configured at 10% of input and **has never
fired once**. Every cached token is billed as though it were prefilled from
scratch. The plumbing exists upstream (`chat_completion/serving.py` passes
`cached_tokens=num_cached_tokens`), so something before that reports 0 — worth
chasing, because fixing it is strictly better than rescaling: it would stop
heavy-cache users being subsidised by light-cache ones.

I nearly called this from a single sample that showed `cached_tokens: 0` on a
167K-token prompt — on an engine that had been up fifteen minutes with a cold
cache, which is exactly the request you would expect to miss. One sample would
have been a guess that happened to be right. The aggregate is the evidence.

### The rates that reproduce the bill

Keeping the out:in ratio at 4.684 — that ratio is the real relative scarcity of
a decoded token versus a prefilled one; only the level was wrong:

    input   $0.5381 -> $0.2837 / 1M   (0.53x)
    output  $2.5202 -> $1.3285 / 1M   (0.53x)

### The caveat that matters more than the numbers

This attributes a FIXED cost. The box is paid for by the hour whether or not
anyone uses it, so per-token rates are only right for the usage mix they were
derived from: double the traffic in the same 8 hours and attribution doubles
while the bill does not move. `ops/box/litellm/derive-pricing.py` exists so this
is a monthly re-run and not an archaeology exercise.

### A denominator that covered a different window than the numerator

The first version of that script reported **3.22x** instead of 1.90x, confidently.
`--since 2026-09-21` selected ~34 h of spend rows but rounded the Prometheus
lookback down to `[1d]`, dividing 34 hours of tokens by 24 hours of machine time.
Nothing errored; the number was simply wrong by 70%. It was caught only because
a hand calculation had been done first and disagreed. The script now derives the
lookback in hours from the same timestamp the SQL uses, and refuses to run if
uptime exceeds the window.

## 2026-09-22: a hook that returns, not raises — and the rest of the reliability work

Shipped rungs 1–3 of the reliability ladder plus the re-derived pricing, all
through the zero-downtime path. Zero real errors across the deploy window.

### The failure hook would have done nothing, and said nothing about it

`worker_unavailable.py` turns the reclaim-time error the team actually sees —

    500 ... Cannot connect to host 172.31.0.246:8001 ssl:<ssl.SSLContext object
        at 0x71cca49e4d70> [Connect call failed ('172.31.0.246', 8001)]

— into a 503 that says the worker is a spot instance, it restarts itself, and
nothing was charged. That string was two problems: it told an engineer nothing
actionable, and it shipped the worker's private IP to every client on every
failure, which is the opposite of the posture the rest of this stack holds.

The first draft **raised** `litellm.exceptions.ServiceUnavailableError`, which is
the obvious thing to write. Reading the call site instead of the docstring —
`litellm/proxy/utils.py:2581` — shows why that is silently useless:

    hook_result = await _callback.async_post_call_failure_hook(...)
    if isinstance(hook_result, HTTPException): transformed_exception = hook_result
    except HTTPException as e:                 transformed_exception = e
    except Exception as e:
        verbose_proxy_logger.exception("[Non-Blocking] Error in ...")   # SWALLOWED

Only a **fastapi HTTPException**, returned or raised, reaches the client. The
CustomLogger docstring says "Can return or raise HTTPException"; a litellm
exception is neither, so it lands in that last clause and is logged as
non-blocking. The hook would have installed cleanly, emitted no error, and
changed nothing — the same shape as `strip_server_tools.py` running for weeks
without a log line because the root logger had no handlers. **A hook that
silently does nothing looks exactly like a hook that works, until the day you
need it.** Read the call site; the docstring described an intention.

### What the ladder actually bought

The 09-22 reclaim recovered well on its own: drain at the 2-minute notice, 503s
instead of dropped connections, persistent-spot-with-stop keeping the instance id
and private IP, `restore-engine.sh` unattended. ~23 min, 42 failed requests. The
only dangerous part was that it worked *because capacity came back* — had it not,
the outage would have run until somebody noticed.

  * **Rung 1** `create-launch-templates.sh` — a launch template per peered region
    so the next move is `run-instances --launch-template` instead of improvising
    AMI ids and subnets under time pressure. It deliberately leaves the subnet
    open, because which AZ has capacity is the one thing that differs every time.
  * **Rung 2** the hook above.
  * **Rung 3** `worker-watchdog.sh` on a 2-minute timer, 15-minute grace. It
    bounds the "nobody noticed" case. `LAUNCH=0` by default and it refuses
    without EC2 rights the hub does not have — a watchdog that starts $20/h
    instances because a health check flapped is worse than the gap it closes.
    It also refuses while the instance is `stopping` or `pending`, because a
    persistent spot request is already bringing the same IP back and a second box
    would solve a problem that is resolving itself.

### A metric that would never have been scraped

The watchdog's first draft wrote `glm_worker_down_seconds` to a `.prom` file "for
Prometheus". Prometheus does not scrape `.prom` files — that is node_exporter's
textfile collector, and this stack has no node_exporter. A dashboard built on
that metric would have been permanently empty. The file is still written, because
`cat`ing it during an incident beats a remembered PromQL expression, but the
comment now says plainly that the live answer is `up{job="vllm"} == 0`.

## 2026-09-23: the watchdog's first night, and it cried wolf 430 times

Installed 2026-09-22 ~11:00 UTC. The owner shut the box down at 11:13 UTC, as
they do every evening. The watchdog then logged `RECOVERY REQUIRED` every two
minutes for **14.3 hours — roughly 430 escalations for a planned stop.**

It was harmless: `LAUNCH=0`, journal only, nothing acted on it. With `LAUNCH=1`
it would have tried to buy a replacement p5 every night. The daily cap would have
bounded that at two instances a night — about $40 of unwanted compute — which is
bounding the damage, not preventing it.

**The defect is that it could not tell "AWS took it" from "the owner turned it
off".** Those are the same observation — `/health` does not answer — and the
whole value of the thing depends on separating them. A watchdog that cries wolf
nightly is worse than no watchdog, because it trains everyone, including whoever
wrote it, to skim past the one morning it is right.

Two signals now separate them:

  * **The clock, which needs no permissions.** Escalate only between 02:00 and
    11:00 UTC (09:00-18:00 ICT), which is where the traffic is and when the box
    is meant to be up. Measured shutdowns: 09-21 11:38, 09-22 11:13. A
    `/opt/llmstack/expected-down` marker covers planned daytime maintenance.
  * **`StateTransitionReason`, which is authoritative and needs EC2 rights.** AWS
    says "User initiated (<time>)" for a deliberate stop and "Service initiated
    (<time>)" for a reclaim -- exactly the distinction required, and it overrides
    the clock whenever the hub is granted the permission to read it.

Escalation also backs off now: once on the first tick past grace, then hourly.
430 identical lines is not more informative than one, and it is much easier to
ignore.

**What this says about the earlier work.** The rung-3 design was reviewed, the
guards were deliberate — `LAUNCH=0`, refuse without IAM, refuse while `stopping`,
cap launches per day — and every one of those guards held. The thing that was
missed was not a guard but a premise: that "worker unreachable" means something
went wrong. It usually did not. Guards limit the blast radius of a wrong
decision; they do not make the decision right. The premise is the part that has
to be checked against how the system is actually operated, and one night of
production checked it in a way no amount of review had.

## 2026-09-23: adopting the live worker into runtime registration

Phase 2 of the spot-anywhere plan. The worker is now registered under its
**instance id** in Postgres via `/model/new`, and the hand-wired
`litellm-config.yaml` entry no longer takes traffic. A worker replacement now
touches **zero files and needs zero restarts** on the LiteLLM side.

Done under live morning traffic with **zero real errors**, through
`ops/box/ZERO-DOWNTIME-LITELLM.md`.

### The coupling the plan missed

The plan said "remove the static entry from `litellm-config.yaml`". That would
have broken the thing it was enabling: `hunter.py:165 load_template()` reads the
deployment **shape** — provider prefix, pricing in both places,
`supported_endpoints` — from exactly that entry, and line 174 `SystemExit`s if
the group is absent. Deleting it would have made every hunter tick abort.

So the entry has to stay and stop routing. `/model/block` cannot do it:

    {"error":{"message":"Cannot edit config-based model.
              Store model in DB via /model/new first.","code":"400"}}

which leaves `model_info.blocked: true` in the YAML itself. **Verified rather
than assumed**, on a temp container with no traffic flipped: 12/12 probes served
by the instance-id deployment, 0 by the blocked one.

Isolating that result took a second pass. The first aggregate showed both
deployments serving, because the temp container and production write to the
*same* spend table and live traffic was flowing through production the whole
time. The probes were only distinguishable by token count. A shared database
makes "who served this" a harder question than it looks.

### Two hunter defects this surfaced

- **`cooldown_time` was hardcoded to 300.** Correct for the fleet the hunter was
  designed for, wrong for the single worker it would actually meet on its first
  run — and 300 s on a single deployment is precisely what turned a 7-minute
  engine outage into a 12.6-minute endpoint outage on 09-17. Now
  `cooldown_for(fleet_size)`: 300 when there is somewhere else to route, 10 when
  there is not.
- **`load_template` copied `blocked` into every worker.** Once the hub entry is
  marked template-only, the flag would have propagated to the whole fleet, which
  would then register successfully and receive nothing. `blocked`, `id` and
  `db_model` are now stripped as template-only fields.

Both have tests. The suite is 34, was 31.

### The shape of the remaining gap

Registration is solved. What still needs a human is everything upstream of it:
the hub has no EC2 rights, so the hunter cannot inventory or launch; and a new
box still needs its stack from a laptop until the S3 tarball path is exercised.
Phase 1 made that tarball buildable and correct — it has not yet been proven on
a real launch.

## 2026-09-23: code review of the IAM commit — 15 findings, all fixed

`/code-review` on `52d0daf` found 15 problems. The two serious ones only
appear once the hub has EC2 rights, which is what that commit was preparing.

### "Not in my inventory" is not "gone"

The hunter deleted every hunter-shaped deployment whose instance it did not
see. Its inventory covers only the configured regions and `glm-fleet`-tagged
instances. Phase 2 had just registered the live worker under its instance id
(us-east-2, no `glm-fleet` tag) and blocked the YAML entry. So the first hunter
tick with EC2 rights would have deleted the only routable deployment, and
deleted every manual re-registration on the next tick. Phase 2 created that
exposure: `ds-p5-usw1` never matched the hunter's `OWNED_ID` pattern.

The hunter now deletes a deployment only when the instance is confirmed
terminated, shutting down, or not found in the region the deployment records.
A failed lookup keeps the deployment. The tick-level test fails without the
fix.

### A person's stop is not always an excuse

The owner stops the worker every evening, so each morning its stop reason
still reads `User initiated (<last night>)`. That does not change when the
morning start fails on capacity, because a refused start changes no state. The
watchdog treated that reason as "expected", so it would have gone silent all day
once the hub could read the reason. Now a person's stop counts only if it
happened after today's working window opened.

Writing the test found a second bug. `date -u -d "<time>"` reads its input in the
**local** zone under uutils coreutils, the `date` on this laptop and on the hub.
GNU `date` reads it as UTC. The hub's zone is UTC, so the bug only hid there.
Every parsed time now spells out `UTC`.

### Smaller findings

- **Launch template tags.** `glm-fleet` is on the template only. On instances it
  put hand-built workers under hunter hygiene: stopped 40 minutes after every
  start, terminated after a 6-hour stop.
- **Launch template script.** It checks the instance profile exists before a
  template names it. It pins the new version by number, not `$Latest`. A failed
  step now exits non-zero instead of reporting success.
- **Instance profile membership.** `create-fleet-iam.sh` now checks the role is
  inside its profile. A run cut short between two calls used to leave an empty
  profile, and every later run reported success.
- **Hub swap rollback.** The old rollback reused the pre-swap association id,
  which the swap retires. It is now a script, `swap-hub-profile.sh`, with a
  preflight and a recorded rollback ARN. The preflight refuses a swap that would
  lock the team out.
- **Import gate.** The import blocks sit behind `adopt_hand_made_iam`. Without
  it, every documented plan failed until the roles existed. A plan with the
  local `random` provider confirmed the gate works.
- **Renderer inputs.** The renderer reads `variables.tf` and `terraform.tfvars`
  instead of hand copies, so `--check` can see Terraform-side drift. The fleet
  tag has one source.
- **Arguments.** Every new script rejects unknown arguments. A typo like
  `--dryrun` used to become a real run.

## 2026-09-24: first failed morning start, recovered by retrying the start

The owner's morning start of the us-east-2 worker failed: no p5 spot capacity.
This was the case the watchdog fix of 09-23 was for, and it behaved as intended.
It escalated once at 02:01 UTC, when the working window opened, and stayed quiet
overnight.

**The placement scores pointed back at the box that had just failed.** Only one
AZ scored above 1: `use2-az1` (3), which is `us-east-2a`, where
`i-0243e2350f50a670a` lives. `ap-northeast-1` did not make the top ten. The
cheapest recovery was also the likeliest: retry `start-instances` on the stopped,
fully provisioned worker every minute. It started within about 15 minutes.
Nothing was rewired, because the worker keeps its instance id and private IP,
and LiteLLM, Prometheus and the watchdog already point at it. The half-provisioned
ap-northeast-1c box was the second choice in the same loop and stayed stopped.

Boot to `/health` 200: **10m45s** (02:16:10 to 02:26:55).

| Phase | Anonymous, 09-23 | With `HF_TOKEN`, 09-24 |
|---|---|---|
| Checkpoint pull | 446 s | **191 s** |
| Weight load | 405 s | 405 s |

The token installed on 09-23 cut the pull by 4.3 minutes, the largest single
recovery-time gain available. The weight load does not change and is now the
long pole.

The watchdog's printed recovery advice now starts with "retry the start"
instead of "launch elsewhere". The first draft of that advice printed
`start-instances --filters`, an option that command does not have. It is fixed,
and the printed commands are checked with `bash -n`. A runbook command that fails
is worse than none, because it fails in the middle of an outage.
