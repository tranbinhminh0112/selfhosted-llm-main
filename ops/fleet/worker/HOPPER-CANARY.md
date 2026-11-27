# Hopper canary: p5.48xlarge spot in us-west-1c, 2026-09-12

Box: `i-001b8f861b5eb67a7`, 8x H100 80 GB HBM3 (driver 595.91.07), 2 TB RAM,
28 TB instance-store stripe, Ubuntu 24.04 DLAMI, persistent spot at $23.29/h
(cap $28), tagged `Owner=reserved` + `glm-role=worker`, SSM-only access
(`p5.rs`). Placement score 5 in `usw1-az3` when every other AZ scored 1-4.

## Recipe followed

The vLLM recipe for H100 (`vllm/vllm-openai:glm53-flash`, TP8, `--kv-cache-dtype
fp8`, glm47/glm45 parsers), nothing from the SM120 stack. The tag is moving: on
2026-09-12 it was vLLM `0.28.1rc1.dev580+g385dce36b` with FlashInfer 0.6.18
(digest `sha256:819ec9c0…`). Checkpoint: `zai-org/GLM-5.3-Flash` pulled from HF
with `hf download` (306 GB in minutes on the p5 network; names+sizes identical
to Tokyo's copy).

## What it took to serve

| # | config | result |
|---|---|---|
| 1 | recipe verbatim | `ValueError: MLA kv_data_type torch.uint8 is not supported` at profiling: the SM90 sparse backend passes vLLM's fp8 *storage* dtype (uint8) to FlashInfer `plan()`. Fix: `ops/box/patches/v0.28/flashinfer_mla_sparse_sm90.py` (one expression). |
| 2 | recipe + fix | healthy in ~12 min; **short 0.20 s, decode 124 tok/s (no MTP), prefill 19.2K tok/s @43K, KV 3.67M tokens fp8 at the recipe's 1M `max-model-len`**; then a 176K-token prompt killed the engine: `CUDA error: an illegal memory access` |
| 3 | + `--max-model-len 524288` (KV 4.45M tokens, 8.49x) | same crash at 176K |
| 4 | without Mooncake | same crash → offload exonerated |
| 5 | ladder on the exact recipe command | 87K OK, ~134K crash |
| 6 | `--enforce-eager` + `CUDA_LAUNCH_BLOCKING=1` | 139K…162K all OK |
| 7 | `--enforce-eager` only | **161K, 201K, 236K, 268K all OK**, prefill 16-20K tok/s, 0 errors; but eager decode = 7 tok/s |
| 8 | `--compilation-config '{"cudagraph_mode":"FULL_DECODE_ONLY"}'` | decode kept (119-120 tok/s) but ~138K still crashes (12K, 50K OK); prefill slower in this mode (50K in 15.5 s) |
| 9 | recipe + `--max-model-len 131072` (containment) | **works**: 49K/107K OK, ~140K → clean HTTP 400, engine healthy after, decode 125 tok/s, KV 4.73M tokens = 36x @128K. Deployable as a ≤128K worker with LiteLLM `enable_pre_call_checks` routing longer requests to a 512K box |
| 10 | Aug-26 digest (`glm53:hopper`), bf16 KV, auto backend (FLASH_ATTN_MLA_SPARSE), MTP-5, 256K, 512 seqs — the config behind vLLM #56564/#56563 (2026-09-14, after a stop/start + reboot) | **works with graphs on**: short 0.11-0.13 s, decode 198-365 tok/s (MTP-5, 1.74 accepted/draft), prefill up to 25.7K tok/s, ladder 49K/107K/161K/201K/236K OK, 267K → clean 400 at the cap, 0 illegal-access, 0 TMA-descriptor lines. KV 2.15M tokens @256K (8.2x). Needs `--max-num-seqs 512` (1024 exceeds the Mamba cache blocks with bf16 KV) |
| 11 | **Tokyo's flags verbatim** on the p5 (fp8_e4m3 KV, 512K, block 2304, MTP-4, 32 seqs, 9728-token steps, long-prefill 2304, Mooncake 120 s lease) on the current digest + both Hopper patches | **WORKS.** short 0.24-0.27 s, decode 140/161/252 tok/s (2.01 accepted tok/draft), prefill ~10K tok/s at 161K-309K, KV 3,568,130 tok = 6.81x at 512K, ladder **49K/107K/161K/201K/236K/309K all OK**, 0 illegal-access, healthy after. This is the profile. |

**Final conclusion (run 11): the crash was the recipe's scheduler defaults, not
fp8 KV, not the context length, and not the FlashInfer SM90 backend.** Tokyo's
`--block-size 2304` + `--long-prefill-token-threshold 2304` +
`--max-num-batched-tokens 9728` + 32 seqs keep every prefill chunk inside the
shapes that path can handle; the recipe's ~1152 block / 8192-token steps / 1024
seqs do not. One config now serves both machines. Earlier reasoning, kept
because it is what narrowed the search:

Conclusion (runs 1-10): the crash needs CUDA graphs of *any* kind to be present (decode-only
graphs are enough to trigger it) and a context above ~131K (2^17) tokens. Eager
mode survives 268K but decodes at 7 tok/s, so eager is not a deployment option.
Root cause not yet located in the graph/prefill interplay; containment is to
cap the worker at 128K context and let LiteLLM's `enable_pre_call_checks`
route longer requests to a 512K box. Upstream report: `UPSTREAM-vllm-hopper-longctx.md`.

## Community data points (2026-09-12)

- vLLM [#56564](https://github.com/vllm-project/vllm/issues/56564), 8x H100 TP8: the auto
  `FLASHINFER_MLA_SPARSE_SM90` is 36-70% slower than `FLASH_ATTN_MLA_SPARSE`
  (237 vs 369 tok/s at c=1; 230 vs 754 at c=8). Same PR / FlashInfer 0.6.18 origin.
- vLLM [#56563](https://github.com/vllm-project/vllm/issues/56563), same image digest as ours:
  forcing FA sparse (bf16 KV, MTP-5, 256K) gives correct output but spams
  "Failed to initialize the TMA descriptor" on zero-extent segments (~88 host
  calls/step); not reproduced on the 2026-08-26 build.
- The DGX Spark 512K write-up's crash is an SM121 shared-memory limit in the
  indexer's `persistent_topk` -- not applicable to H100.

## Why the p5 holds FEWER KV tokens than Tokyo despite 640 GB vs 384 GB

MLA replicates the compressed KV latent on **every** TP rank -- it is not
sharded -- so the token count follows *per-GPU* KV memory, not the box total.
Measured on both: **7,100 B/token** (Tokyo, 28 GiB pinned, 4,234,633 tok) vs
**7,117 B/token** (p5, 23.65 GiB, 3,568,130 tok); 28/23.65 = 1.184 against
4.23M/3.57M = 1.187. If the cache were sharded, TP8 would halve the per-GPU
cost per token and the p5 would hold ~2x. Per-GPU budget: 95.6 GiB card x 0.90
- 48.5 GiB NVFP4 weights (Tokyo) vs 79.6 GiB x 0.90 - 39.3 GiB FP8 weights and
a larger graph pool (p5). Levers, cheapest first: `--gpu-memory-utilization
0.95` (~+600K tokens), NVFP4 weights on Hopper (+15 GiB/GPU but Marlin BF16
math instead of FP8 tensor cores), DP attention (removes the replication
entirely; large config change).

## Considered and deferred: disaggregated prefill/decode (NIXL)

The recipe's other deployment mode. Verified in the image: `NixlConnector`
*does* support this model's shape -- `base_scheduler.py` branches on
`MambaSpec`, co-allocates mamba scratch slots, truncates prefill for mamba
requests, and `ssm_conv_transfer_utils.py` decomposes **GDN (Gated Delta Net)**
conv state, which is what the KDA layers are. Deferred anyway:

- The model needs a whole node (FP8 at TP4 = 76.5 GiB on an 80 GB card), so
  P/D means **two nodes minimum**. Two *unified* nodes cost the same, give 2x
  capacity, and stay independent -- which matters on spot, where P/D makes
  workers stateful pairs and a lost decode worker discards transferred KV.
- KV transfer is 7,100 B/token = **1.26 GB for a p90 178K-token prompt**. Fine
  in-AZ (~0.15 s on a normal ENI, less on EFA), fatal across regions (5-10 s of
  TTFT and ~$0.03/request), so it would pin the fleet to one AZ.
- This canary was launched without EFA interfaces (`lspci | grep efa` = 0);
  RDMA needs them attached at launch plus a placement group.
- `--long-prefill-token-threshold` already buys the head-of-line-blocking fix
  by time-slicing instead of machine-slicing.

Revisit at 3+ sustained nodes in one AZ on reliable capacity. The interesting
version then: **g7e as decode nodes** (96 GB cards = more KV per dollar) and
**p5 as prefill nodes** (FP8 tensor cores, 10-25K tok/s); the KV format matches
(fp8_e4m3, model-defined latent dims).

## Numbers vs Tokyo (g7e, NVFP4, 4x RTX PRO 6000)

| | Tokyo (g7e) | p5, **Tokyo config** (run 11) | p5, FA3 + bf16 KV (run 10) |
|---|---|---|---|
| short completion | 0.31 s | 0.24-0.27 s | 0.11-0.13 s |
| decode 400 tok | 107-112 tok/s (MTP-4) | 140-252 tok/s (MTP-4, 2.01 acc/draft) | 198-365 tok/s (MTP-5, 1.74) |
| prefill | ~8K tok/s | ~10K tok/s at 161K-309K | up to 25.7K tok/s |
| KV pool | 4.23M tok @512K (8.08x) | 3.57M tok @512K (6.81x) | 2.15M tok @256K (8.20x) |
| longest prompt served | 178K (production) | **309K** | 236K |
| MoE experts | Marlin NVFP4 | Triton FP8 (EP untested) | Triton FP8 |
| attention | FlashInfer SM90 sparse, FA2 | FlashInfer SM90 sparse, FA3 | FLASH_ATTN_MLA_SPARSE |

Not yet measured on the p5: MTP (`--speculative-config`), `--enable-expert-parallel`
(DeepGEMM), Mooncake under load, multi-user load, the 30 s lease vs read time.

## Stop/start gotchas seen on 2026-09-14

- Instance store wiped → checkpoint re-download (HF, ~90 s); `/tmp` wiped too (tmpfs). Docker images on the EBS root survive.
- After the start, NCCL init failed twice with `unhandled cuda error`; dmesg: `NVRM: NVLink fabric state cached by the driver is out of sync [NV_ERR_FABRIC_STATE_OUT_OF_SYNC]` although `nvidia-fabricmanager` was active and `nvidia-smi -q` reported Fabric `Completed/Success`. Restarting the fabric manager did not help; a **reboot** (keeps the instance store) fixed it: 0 out-of-sync lines since. Bootstrap rule: check the fabric state before starting vLLM and reboot once on this error.
- `btop` 1.3.0 (Ubuntu 24.04) crashes on this 192-vCPU box at common terminal sizes (`Cpu:: deque::_M_range_check`); 1.4.7 static build at `~/.local/bin/btop` is clean.

## Operational notes

- `hf download --local-dir` does not populate `~/.cache/huggingface`; mount the
  local dir and pass its path.
- Boot ≈ 12 min with graph capture (two capture passes, 254 s + 31 s), ≈ 7 min eager.
- `glm-tps [interval]` on the box prints prompt/gen tok/s from `/metrics`.
- Every crash container was kept (`vllm_engine_*_crashN`) until the diagnosis
  was done; `docker logs` on them has the full traces.
