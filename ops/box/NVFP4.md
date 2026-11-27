# nvidia/GLM-5.3-Flash-NVFP4 — IN PRODUCTION since 2026-09-11 (attempt log, numbers and promotion checklist: `nvfp4-test/README.md`)

| | |
|---|---|
| Path | `/home/ubuntu/glm-5-3-flash-nvfp4` (EBS root; copy to NVMe before serving) |
| Revision | `423acf37583782c51c142d145aef733d72943d93` (2026-09-09), ungated, MIT |
| Size | **190.4 GiB**, 33 shards, all sha256-verified against the HF API (`.expected-sha256` in the dir) |
| Format | ModelOpt 0.47 `nvfp4_experts_dense_mlp-kv_fp8_cast`: routed experts + dense MLP (layers 0–2) in NVFP4 g16; attention, gate, shared experts, lm_head, embeddings BF16; KV FP8 |
| Architecture | identical `glm5_next` layout to the FP8 model; **MTP head retained** |

## NVIDIA's accuracy table (BF16 → NVFP4)

GPQA-D 92.17→92.11 · SciCode 56.21→57.69 · MMMU-Pro 76.88→76.30 · AA-LCR 71.00→71.06 ·
IFBench 61.30→60.54 · **Terminal-Bench 2.1 82.58→83.15**. Recovery ≥98.7 % throughout.

## Why bother: KV cache, not speed

FP8 weights ≈ 76.5 GiB/GPU → NVFP4 ≈ 47.6 GiB/GPU, freeing ≈ 29 GiB/GPU. Today's KV
cache is 6.52 GiB (984,897 tokens, **1.88×** concurrency at 512K). ≈ 34 GiB of KV ≈
5.1 M tokens ≈ **~10×** at 512K. That is the constraint engineers actually hit.

## SM120 path — verified in this build, unproven on a GPU

* Dense FP4: `cutlass_scaled_mm_supports_fp4(120) = True`.
* Routed experts: `FLASHINFER_B12X` — FlashInfer 0.6.18 `fused_moe/cute_dsl/blackwell_sm12x`,
  native SM120/121 NVFP4 W4A4, block 16. Device gate, quant scheme, activation and
  routing checks all pass for this model.
* **It is not auto-selected.** Pass `--moe-backend flashinfer_b12x` explicitly.
* **It requires no expert parallelism.** Do not copy NVIDIA's `--enable-expert-parallel`
  (EP measured neutral on this PCIe box anyway).
* Fallback: `--moe-backend marlin` (W4A16, works on SM75+, weight-only).
* Baseline to beat on prefill: the FP8 experts run on DeepGEMM (native FP8 tensor cores).

## Proposed serve delta (untested)

```
-v /opt/dlami/nvme/glm-5-3-flash-nvfp4:/models/glm-5-3-flash-nvfp4:ro
--model /models/glm-5-3-flash-nvfp4
--moe-backend flashinfer_b12x
--kv-cache-memory 36000000000        # ~34 GiB; measure free VRAM after load and adjust
# keep: TP 4, --kv-cache-dtype fp8_e4m3, MTP-4, batched-tokens 4864, gpu-util 0.90, no EP
```

## Test plan (needs all 4 GPUs → ~40 min downtime)

1. Parallel rsync to NVMe (~2 min at 2 GB/s).
2. Start NVFP4 with the delta; confirm the boot log says
   `Using 'flashinfer_b12x' NvFp4 MoE backend`, and read actual KV tokens / 512K concurrency.
3. Canary, headless Claude Code 4-tool test, TTFT p95 / decode TPS micro-bench,
   MTP acceptance — same numbers as the FP8 baseline in FINDINGS.md.
4. A long agentic run, not a smoke test: the known NVFP4 failure mode is *intermittent*
   expert-output degradation when activation scales are off.
5. Same evals on both, per BENCHMARK-PLAN.md.
