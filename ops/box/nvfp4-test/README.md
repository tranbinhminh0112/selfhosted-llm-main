# NVFP4 evaluation on the GLM box — attempt log

Under test: `nvidia/GLM-5.3-Flash-NVFP4` rev `423acf37` (190.4 GiB), staged at
`/opt/dlami/nvme/glm-5-3-flash-nvfp4`. The goal is KV cache headroom: FP8 today
gives 6.52 GiB of KV = 984,897 tokens = 1.88x concurrency at 512K; NVFP4 weights
free roughly 29 GiB per GPU for KV. Constraint: the box only has production
windows, so every boot is gated by `preflight.py` and bounded by the watchdog in
`boot-with-rollback.sh`.

## How to run an attempt

1. Edit this unit (`vllm-glm-nvfp4.service`).
2. `scp` the unit and scripts to the box and `sudo install` them (unit to
   `/etc/systemd/system/`, scripts to `/usr/local/bin/`), then
   `sudo systemctl daemon-reload`.
3. `python3 /usr/local/bin/exclude-mtp-layer.py /opt/dlami/nvme/glm-5-3-flash-nvfp4`
   once per download (config-only, idempotent, keeps `.orig`; NVMe is instance
   store, so a re-download needs it again), then
   `python3 /usr/local/bin/preflight.py --unit /etc/systemd/system/vllm-glm-nvfp4.service`
   must exit 0. `--model-dir <shadow>` runs it against a copy without touching
   the checkpoint.
4. `setsid nohup /usr/local/bin/boot-with-rollback.sh >/tmp/nvfp4-wrapper.log 2>&1 &`
   then `tail -f /tmp/nvfp4-wrapper.log`. Detached, so the crash guard outlives
   the ssh session. `WATCHDOG_MIN` defaults to 10: a healthy FP8 boot takes
   ~6.5 min (init engine 344 s, graph capture 75 s), so a shorter timer would
   kill a good boot. The fast path on a crash is the guard (~10 s), not the
   timer.
5. On success, run the A/B measurements listed below.
6. `/usr/local/bin/rollback-to-fp8.sh` is always the way back.

## FP8 baseline (2026-09-11 04:03 UTC, same box, same method)

- Short completions: 0.24–0.30 s (x3).
- Decode: 102.5 and 119.1 tok/s (400-token, temperature 0).
- KV: 984,897 tokens, 1.88x at 512K.
- MoE backend: DeepGEMM FP8.
- GPU prefix hit: 39% this boot.

## NVFP4 measured (attempt 5, 2026-09-11 07:01 UTC, `ab-measure.sh` + `prefill.py`)

| metric | FP8 (04:03 baseline) | NVFP4 |
|---|---|---|
| MoE backends | DeepGEMM FP8 | Marlin NVFP4 (45 layers) + Triton BF16 (MTP layer 45) |
| model weights / GPU | ~77 GiB | 48.51 GiB |
| KV pool | 6.52 GiB pinned | 31.48 GiB profiled (util 0.90) |
| KV tokens | 984,897 | **4,761,044 (4.83x)** |
| concurrency @512K | 1.88x | **9.08x** |
| short completion | 0.24–0.30 s | 0.31–0.32 s (first call 2.36 s, cold) |
| decode 400 tok greedy | 102.5 / 119.1 tok/s | 107.4 / 112.0 tok/s |
| MTP-4 | — | 1.60 accepted tok/draft |
| prefill 2.7K / 10.7K / 43K / 176K tok | not measured with this script | 6958 / 8124–8209 / 8041 / 7338 tok/s (first-ever 10.7K call 24 s: one-time warmup) |
| VRAM after 176K prefill | — | 94.9 / 97.9 GB (rest 87.6): pin `--kv-cache-memory` ~3 GiB under 31.48 if adopted |
| headless Claude Code, fix 2 bugs w/ pytest | passes | 7 turns, 14 s, 107K prompt tok, both fixes correct |
| greedy `def fibonacci(n):` | — | coherent |

FP8 prefill with the same `prefill.py` still owed (measure on the next FP8 boot).

## A/B measurements to take

- Boot-log backend line.
- KV tokens + 512K concurrency line.
- errors=0.
- x3 short completions.
- x2 400-token decode at temperature 0.
- MTP acceptance.
- Headless Claude Code 4-tool test.
- Canary through the tunnel.
- One long agentic run. The known NVFP4 failure mode is intermittent
  expert-output degradation, so a smoke test is insufficient.
- Then evals per `../../BENCHMARK-PLAN.md`.

## Decision (2026-09-11 07:20 UTC): keep NVFP4 serving

Chosen by the owner after the long run: 52 turns, 1.69M prompt tokens, 0 engine
errors, coherent output. Two rows were not strictly met -- KV 4.83x vs the 5x
line, and FP8 prefill with `prefill.py` was never measured -- judged a rounding
miss and a measurement gap, not a regression signal.

### Promotion state

- `vllm-glm-nvfp4.service` is **enabled** (`[Install]` added) and pins
  `--kv-cache-memory=28 GiB` for the next boot; the running engine still has
  the profiled 31.48 GiB until it restarts.
- `vllm-glm.service` (FP8) is **disabled, not removed**: `rollback-to-fp8.sh`
  still works unchanged and the FP8 weights stay on NVMe/EBS.
- `model-nvme-sync-nvfp4.service` mirrors `/home/ubuntu/glm-5-3-flash-nvfp4`
  (EBS, 191 GB -- it exists; an earlier note here claiming it did not was
  wrong) to NVMe at boot, so a stop/start of the instance comes back on NVFP4.
  **The sync uses `--delete` and overwrote the patched `config.json` /
  `hf_quant_config.json` on the 08:13 restart** (boot died on the MTP layer
  again, crash guard + re-patch + restart: 14 min instead of 9). The EBS copy
  is therefore the source of truth: `exclude-mtp-layer.py` has been applied to
  it, and must be re-applied there after any re-download.
- 08:27 UTC restart: `--max-num-seqs 32`, `--max-num-batched-tokens 9728`,
  `--long-prefill-token-threshold 2304`, KV pinned 28 GiB = 4,234,633 tokens
  (8.08x at 512K); LiteLLM `max_parallel_requests: 32`. Reason: production
  showed running never above 9 of 12 while 13 waited, queue p90 55 s, KV
  31-40% -- one 178K prompt owned the 4864-token step. Watch
  `vllm:num_requests_waiting`, queue-time p90, `vllm:num_preemptions_total`.
- FP8 prefill vs NVFP4 closed from production Prometheus (peak 19.1K vs 18.9K
  tok/s, prefill p90 15.0 vs 14.2 s): parity.
- Fleet (2026-09-12): the FP8 checkpoint's home is S3
  (`s3://vd-glm-artifacts/checkpoints/glm-5-3-flash-fp8/`) for the p5/H100
  profile; if the EBS copy on the hub is removed, `rollback-to-fp8.sh` needs an
  `s5cmd` pull first.
- Still owed: `--max-num-seqs 12`
  was sized for 1.88x KV concurrency and can now be raised (needs a restart).

## Decision rule

Adopt only if: zero errors in the long run, TTFT and decode within ~10% of FP8
or better, and measured KV >= 5x. Otherwise stay on FP8 and record the numbers.

## Attempt log

| # | date (UTC) | backend / flags | result | root cause | downtime |
|---|---|---|---|---|---|
| 1 | 2026-09-11 04:09 | `--moe-backend flashinfer_b12x`, TP=4, no EP | rejected before weight load; engine crash-looped 5x | oracle: model sets `swiglu_limit=10.0` and B12X is not in `NVFP4_BACKENDS_WITH_CLAMP` (vLLM's `FlashInferB12xExperts` never passes `swiglu_limit` to `B12xMoEWrapper`, although the SM12x kernels accept it) | part of a 26 min outage |
| 2 | 2026-09-11 04:22 | `--moe-backend marlin`, TP=4, no EP | weights loaded in 43 s, then `RuntimeError: The size of tensor a (256) must match the size of tensor b (512) at non-singleton dimension 1` in `_load_w2` | **Corrected 05:10 UTC after reading the full traceback:** the frame is `spec_decode/mtp/speculator.py:load_draft_model` — the 45 target layers had loaded; it died on the **MTP draft layer 45**, which the NVFP4 checkpoint stores in BF16 (`down_proj [4096,2048]`, no scales) but does not list in `exclude_modules` (only layers 0–44's `self_attn*`/`mlp.gate`/`shared_experts*`). vLLM allocates packed uint8 `[4096, ipp//2]` and the loader narrows BF16 to `[4096, 2048//tp]`: 256 vs 512 at TP=4, 1024 vs 2048 under EP. A factor-2 packing mismatch — **EP does not fix it**. Fix: `exclude-mtp-layer.py` adds `model.layers.45*` (+ the `language_model` spelling) to the checkpoint's `ignore`/`exclude_modules`; verified in-container that `ModelOptNvFp4Config.is_layer_excluded` then excludes every layer-45 module and nothing else changes. Preflight C3 PASS on a shadow copy, still FAIL on the unpatched dir | same outage; FP8 restored 04:35:41 |
| 3 | 2026-09-11 05:30 | `--enable-expert-parallel --moe-backend marlin`, TP=4, checkpoint config patched for layer 45 | Marlin loaded all 45 NVFP4 layers (39.5 s), then `ValueError: moe_backend='marlin' is not supported for unquantized MoE. Expected one of ['triton', 'batched_triton', 'flashinfer_trtllm', 'flashinfer_cutlass', 'aiter']` | `--moe-backend` is one global flag; the now-unquantized MTP layer 45 goes through `select_unquantized_moe_backend`, which only lets `humming` fall through to auto. Crash guard stopped the unit at 2.3 min (NRestarts=0), automatic rollback, FP8 healthy 05:40:58 | 8.5 min (05:32–05:41) |
| 4 | 2026-09-11 05:46 | as 3 + bind-mounted `ops/box/patches/unquantized.py` (marlin fell through to **auto** on unquantized layers) | Marlin loaded the NVFP4 layers (27 s); auto picked FlashInfer CUTLASS BF16 for MTP layer 45, whose `fused_moe_120` kernel is JIT-compiled at boot: 96/97 objects over 9 min, then `jit_utils.cuh:21: fatal error: nvrtc.h: No such file or directory` | image has `cuda-nvrtc-13-0` (runtime) and nvcc but no NVRTC header on the include path (one exists inside the pip wheel at `dist-packages/nvidia/cu13/include/nvrtc.h`). Also: the container is `--rm`, so a FlashInfer JIT would be redone every boot unless `/root/.cache/flashinfer` is mounted. Crash guard 05:55:39, rollback automatic | 18 min (05:46–06:04) |
| 5 | 2026-09-11 06:52 | as 4, patch now maps marlin/emulation → **triton** on unquantized layers | **BOOTED.** healthy 07:01:28 (~9 min incl. store recreate; weights 27.9 s, init engine 355 s), 0 errors. Numbers below | — | switch only (FP8 was idle) |

## Candidate order

1. EP + marlin.
2. EP + emulation, if 1 fails at load (isolates loader vs kernel; correctness
   and KV only).
3. EP + flashinfer_cutlass — **blocked in this image** (attempt 4): its
   `fused_moe_120` JIT needs `nvrtc.h`. Unblocking it means adding
   `CPATH=/usr/local/lib/python3.12/dist-packages/nvidia/cu13/include` (or
   `cuda-nvrtc-dev`) to the container AND mounting `/root/.cache/flashinfer`
   so the ~9 min compile happens once, not every boot. Preflight B11 refuses
   any FlashInfer backend until then.
4. B12X native W4A4 needs two patches: clamp plumbing in the wrapper
   (`activation="swigluoai_uninterleave", swiglu_alpha=1.0, swiglu_beta=0.0,
   swiglu_limit=10.0`, matching vLLM's reference
   `silu_and_mul_with_clamp(limit, 1.0, 0.0)`), plus a `_load_w2` packed-dim
   fix since B12X refuses EP. Also a temperature-0 output comparison vs FP8
   before any team exposure.

## Preflight checks that exist because of an outage

- B2/B3: NVFP4 oracle legality (attempt 1, clamp).
- C3: MTP layer 45 dtype vs allocated slot (attempt 2).
- B10: unquantized oracle for the excluded MTP layer under the same `--moe-backend`,
  judging a bind-mounted patched `oracle/unquantized.py` when the unit has one
  (attempt 3).
- B11: any FlashInfer backend JIT-compiles at boot; FAIL while the image has no
  `nvrtc.h` on the include path, WARN about the per-boot compile otherwise
  (attempt 4).

## Store hygiene

Both engines serve as `glm-5-3-flash`. The switch/rollback scripts recreate
`mooncake_master` (empty store) so FP8-computed KV blocks are never loaded by
NVFP4, or vice versa.
