# Draft upstream report: GLM-5.3-Flash on H100 — illegal memory access above ~131K context when CUDA graphs are enabled

**Image:** `vllm/vllm-openai:glm53-flash` @ `sha256:819ec9c063412e5730d1b0e82046ba540d1bf991f3c4f661a849aae8a0c52374`
(vLLM `0.28.1rc1.dev580+g385dce36b`, FlashInfer 0.6.18). **Hardware:** p5.48xlarge, 8x H100 80GB HBM3, driver 595.91.07.
**Model:** `zai-org/GLM-5.3-Flash` (FP8). Command = the recipe:

```
vllm serve zai-org/GLM-5.3-Flash --tensor-parallel-size 8 --kv-cache-dtype fp8 \
  --tool-call-parser glm47 --enable-auto-tool-choice --reasoning-parser glm45
```

## Bug 1 (blocks the recipe as written): fp8 KV rejected by FlashInfer plan()

`FLASHINFER_MLA_SPARSE_SM90` is selected; at profiling:
`ValueError: MLA kv_data_type torch.uint8 is not supported. Supported dtypes: [torch.float16, torch.bfloat16, torch.float8_e4m3fn]`.
`FlashInferMLASparseSM90Builder.__init__` passes `kv_cache_spec.dtype` (the
uint8 storage dtype vLLM allocates for fp8 caches) to `_SM90State`, which hands
it to `BatchMLAPagedAttentionWrapper.plan(kv_data_type=...)`; the run path
already does `kv_c_and_k_pe_cache.view(torch.float8_e4m3fn)`. Fix (verified):
```python
self.state = _SM90State(device, impl.num_heads,
    torch.float8_e4m3fn if impl.use_fp8_kv_cache else kv_cache_spec.dtype, ...)
```

## Bug 2: engine dies on prompts longer than ~131K tokens when CUDA graphs are on

With bug 1 patched, a single `/v1/completions` request with a ~134K-token
prompt (`max_tokens=1`) kills all workers:
`torch.AcceleratorError: CUDA error: an illegal memory access was encountered`,
surfacing at `flashinfer_mla_sparse_sm90.py:_kv_lens_host` (host sync) in
`build_attn_metadata`. Reproduced identically:
- with and without `--kv-transfer-config` (MooncakeStoreConnector);
- with `--max-model-len 1048576` (default) and `524288`;
- with `cudagraph_mode=FULL_AND_PIECEWISE` (default) and `FULL_DECODE_ONLY`.

Length ladder (default config): 87K OK, ~134K crash. **Does not reproduce**
with `--enforce-eager` (161K, 201K, 236K, 268K-token prompts all succeed, with
or without `CUDA_LAUNCH_BLOCKING=1`). So the fault requires CUDA graphs to be
present and a context above ~2^17 tokens; eager decode (7 tok/s vs 124 tok/s
with graphs) is not a workaround.

Reproducer: `python3 prompt_ladder.py` (random-word prompts of 65K/100K/131K/
150K/176K words, `max_tokens=1`, temperature 0), one boot per config.
Logs of each crashed container are available on request.
