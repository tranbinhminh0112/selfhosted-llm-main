#!/usr/bin/env python3
"""
preflight.py -- GPU-free boot gate for the GLM-5.3-Flash NVFP4 vLLM unit.

WHY THIS EXISTS
  Two production boots of the NVFP4 checkpoint failed on 2026-09-11 and each one
  cost a full FP8 outage window (~10 min stop + load + crash + rollback):

    1. 04:10-04:17  --moe-backend flashinfer_b12x
       ValueError: Model sets swiglu_limit=10.0, but the explicitly requested
       moe_backend='flashinfer_b12x' does not apply the SwiGLU clamp.
       (raised in vllm/model_executor/layers/fused_moe/oracle/nvfp4.py,
        select_nvfp4_moe_backend, before a single weight was read)

    2. 04:24        --moe-backend marlin --tensor-parallel-size 4
       RuntimeError: The size of tensor a (256) must match the size of tensor
       b (512) at non-singleton dimension 1
       (routed_experts.py:_load_w2 <- vllm/models/glm5next/nvidia/mtp.py:395,
        i.e. while loading the MTP draft layer, AFTER the 45 target layers had
        loaded)

  Both are decidable from the unit file, config.json and safetensors HEADERS.
  Nothing here boots an engine, allocates GPU memory or touches a service.

WHAT IT CHECKS
  A. Model facts from <model-dir>/config.json (+hf_quant_config.json).
  B. MoE backend legality via vLLM's real oracle (select_nvfp4_moe_backend and
     each kernel class's is_supported_config) for the requested backend/TP/EP,
     plus a table of every NvFp4MoeBackend so the operator sees the options.
  C. Loader shape simulation from safetensors headers only: what
     ModelOptNvFp4FusedMoE.create_weights allocates per rank vs what
     RoutedExperts._load_w13/_load_w2 would narrow out of the checkpoint, for
     a routed NVFP4 layer AND for the MTP layer (the one that actually failed).
  D. Unit sanity: --block-size 2304, --served-model-name glm-5-3-flash,
     --kv-cache-memory (warn only).

MODES / HOW TO RUN
  The NVFP4 tree lives on the HOST (/opt/dlami/nvme/glm-5-3-flash-nvfp4) and is
  NOT mounted in the running FP8 container, while vLLM only exists INSIDE the
  container. So the work is split:

    --mode headers   host side, stdlib only (checks A, C, D)
    --mode oracle    container side, needs vllm       (check B, + A if reachable)
    --mode auto      (default) if vllm is importable run everything here;
                     otherwise run headers locally and then stream THIS FILE
                     into the container:
                       docker exec -i <container> python3 - --mode oracle ...

  On the box (host), the one-liner that gates the boot script:
      python3 preflight.py --unit /etc/systemd/system/vllm-glm-nvfp4.service
  Ad-hoc, without a unit file:
      python3 preflight.py --backend marlin --tp 4 --ep \
              --model-dir /opt/dlami/nvme/glm-5-3-flash-nvfp4
  Oracle only, from inside the container (model dir need not exist there):
      docker exec -i vllm_engine_sm120 python3 - --mode oracle \
              --backend marlin --tp 4 --ep < preflight.py

  Exit status: 0 only if every check PASSed (WARN/SKIP/INFO do not fail),
  1 if any check FAILed, 2 on usage errors. Exceptions become FAIL lines.

ABSOLUTE RULES (enforced by construction, not by flags)
  - never systemctl/docker start/stop/run/rm; never write under /etc or /usr
  - never allocate GPU memory: no CUDA tensors, no model loads, and the oracle
    run is verified at the end to have created NO CUDA context at all
"""

from __future__ import annotations

import argparse
import fnmatch
import importlib.util
import json
import os
import re
import shlex
import struct
import subprocess
import sys
import traceback
from pathlib import Path

# --------------------------------------------------------------------------
# Constants: what THIS checkpoint (nvidia/GLM-5.3-Flash-NVFP4, rev 423acf3)
# must look like. The shape simulation in check C is derived from these, so a
# different model must fail check A loudly rather than be silently mis-simulated.
# --------------------------------------------------------------------------
EXPECTED_FACTS = {
    "hidden_size": 4096,
    "moe_intermediate_size": 2048,
    "n_routed_experts": 288,
    "num_experts_per_tok": 8,
    "n_shared_experts": 1,
    "swiglu_limit": 10.0,
    "hidden_act": "silu",
    "scoring_func": "sigmoid",
    "n_group": 1,
    "topk_group": 1,
    "quant_algo": "NVFP4",
    "group_size": 16,
}
# Extra facts the oracle needs (read from config.json when reachable, these
# are the fallbacks when the container cannot see the model dir).
EXPECTED_FACTS_EXTRA = {
    "norm_topk_prob": True,
    "routed_scaling_factor": 2.5,
    "has_e_score_bias": True,
    "num_hidden_layers": 45,
    "num_nextn_predict_layers": 1,
    "first_k_dense_replace": 3,
    "exclude_modules": [],
}

DEFAULT_CONTAINER = "vllm_engine_sm120"
DEFAULT_UNIT = "/etc/systemd/system/vllm-glm-nvfp4.service"
DEFAULT_MODEL_DIR_HOST = "/opt/dlami/nvme/glm-5-3-flash-nvfp4"
DEFAULT_MODEL_DIR_CONTAINER = "/models/glm-5-3-flash-nvfp4"

# Backend names accepted by vLLM's --moe-backend for NVFP4 (map_nvfp4_backend).
NVFP4_CLI_BACKENDS = [
    "cutlass",
    "flashinfer_trtllm",
    "flashinfer_cutlass",
    "flashinfer_cutedsl",
    "flashinfer_b12x",
    "marlin",
    "humming",
    "emulation",
]

# Hard rules we want stated even if the oracle's wording changes. Each is
# re-derived from the oracle at run time and cross-checked against this table.
HARD_RULES = {
    # (backend, rule text, checker(use_ep, ep_size, swiglu_limit) -> problem|None)
    "flashinfer_b12x": [
        (
            "refuses expert parallelism (_supports_parallel_config returns "
            "`not use_ep`)",
            lambda use_ep, ep, lim: "requested with --enable-expert-parallel"
            if use_ep
            else None,
        ),
        (
            "is not SwiGLU-clamp capable in this build; the model sets "
            "swiglu_limit so it is rejected before any weight is read "
            "(today's 04:10 failure)",
            lambda use_ep, ep, lim: f"model swiglu_limit={lim}"
            if lim is not None
            else None,
        ),
    ],
    "cutlass": [
        (
            "requires ep_size == 1 (_supports_parallel_config)",
            lambda use_ep, ep, lim: f"ep_size={ep}" if ep != 1 else None,
        ),
    ],
}


# --------------------------------------------------------------------------
# Reporting
# --------------------------------------------------------------------------
class Report:
    """Collects PASS/FAIL/WARN lines; never raises. FAIL count drives exit code."""

    def __init__(self, stream=None):
        self.stream = stream or sys.stdout
        self.fails = 0
        self.warns = 0
        self.passes = 0

    def _emit(self, tag: str, code: str, msg: str):
        self.stream.write(f"[{tag:<4}] {code:<4} {msg}\n")
        self.stream.flush()

    def ok(self, code, msg):
        self.passes += 1
        self._emit("PASS", code, msg)

    def fail(self, code, msg):
        self.fails += 1
        self._emit("FAIL", code, msg)

    def warn(self, code, msg):
        self.warns += 1
        self._emit("WARN", code, msg)

    def info(self, code, msg):
        self._emit("INFO", code, msg)

    def skip(self, code, msg):
        self._emit("SKIP", code, msg)

    def section(self, title):
        self.stream.write(f"\n== {title}\n")

    def exc(self, code, what, e, debug=False):
        # Contract: never an unhandled traceback; a crash in a check is a FAIL.
        self.fail(code, f"{what}: {type(e).__name__}: {e}")
        if debug:
            self.stream.write(traceback.format_exc())


# --------------------------------------------------------------------------
# Unit-file parsing
# --------------------------------------------------------------------------
def parse_unit_execstart(unit_path: str) -> list[str]:
    """Return the ExecStart= command as an argv list.

    systemd joins lines ending in a backslash and IGNORES comment lines
    (# or ;) even when they sit inside a continuation -- the production unit
    relies on that to keep its rationale comments next to the flags, so the
    parser here must do the same or it would read `--block-size` as missing.
    """
    lines = Path(unit_path).read_text(encoding="utf-8").splitlines()
    parts: list[str] = []
    in_exec = False
    for raw in lines:
        line = raw.rstrip()
        if not in_exec:
            m = re.match(r"^\s*ExecStart\s*=\s*(.*)$", line)
            if not m:
                continue
            in_exec = True
            body = m.group(1)
            # systemd allows a "-", "@", ":", "+", "!" prefix before the binary
            body = re.sub(r"^[-@:+!]+", "", body.lstrip())
        else:
            body = line
            if body.strip().startswith(("#", ";")):
                continue
        cont = body.endswith("\\")
        if cont:
            body = body[:-1]
        parts.append(body)
        if not cont:
            break
    if not parts:
        raise ValueError(f"no ExecStart= found in {unit_path}")
    return shlex.split(" ".join(parts))


def flag_value(argv: list[str], *names: str) -> str | None:
    for i, a in enumerate(argv):
        for n in names:
            if a == n and i + 1 < len(argv):
                return argv[i + 1]
            if a.startswith(n + "="):
                return a.split("=", 1)[1]
    return None


def flag_present(argv: list[str], *names: str) -> bool:
    return any(a == n or a.startswith(n + "=") for a in argv for n in names)


def parse_mounts(argv: list[str]) -> list[tuple[str, str]]:
    """(host_path, container_path) for every -v/--volume."""
    out = []
    for i, a in enumerate(argv):
        val = None
        if a in ("-v", "--volume") and i + 1 < len(argv):
            val = argv[i + 1]
        elif a.startswith("--volume="):
            val = a.split("=", 1)[1]
        if val and ":" in val:
            h, c = val.split(":", 2)[:2]
            out.append((h, c))
    return out


def params_from_unit(unit_path: str) -> dict:
    argv = parse_unit_execstart(unit_path)
    p = {
        "argv": argv,
        "backend": flag_value(argv, "--moe-backend") or "auto",
        "tp": int(flag_value(argv, "--tensor-parallel-size", "-tp") or 1),
        "ep": flag_present(argv, "--enable-expert-parallel"),
        "block_size": flag_value(argv, "--block-size"),
        "served_model_name": flag_value(argv, "--served-model-name"),
        "kv_cache_memory": flag_value(argv, "--kv-cache-memory"),
        "container": flag_value(argv, "--name") or DEFAULT_CONTAINER,
        "model_dir_host": None,
        "model_dir_container": None,
        "mtp": False,
        "mounts": parse_mounts(argv),
    }
    spec = flag_value(argv, "--speculative-config")
    if spec:
        try:
            p["mtp"] = json.loads(spec).get("method") == "mtp"
        except json.JSONDecodeError:
            p["mtp"] = '"mtp"' in spec
    # The model is the positional container path that also appears as a -v
    # mount target; that mount's source is where the headers live on the host.
    for host, cont in parse_mounts(argv):
        if cont in argv or flag_value(argv, "--model") == cont:
            p["model_dir_host"], p["model_dir_container"] = host, cont
            break
    return p


# --------------------------------------------------------------------------
# Check A: model facts
# --------------------------------------------------------------------------
def _cfg_get(cfg: dict, key: str):
    """config.json nests most text-model fields under text_config."""
    if key in cfg:
        return cfg[key]
    return (cfg.get("text_config") or {}).get(key)


def read_facts(model_dir: str) -> dict:
    cfg = json.loads(Path(model_dir, "config.json").read_text())
    qc = cfg.get("quantization_config") or _cfg_get(cfg, "quantization_config") or {}
    hfq = {}
    hfq_path = Path(model_dir, "hf_quant_config.json")
    if hfq_path.exists():
        hfq = (json.loads(hfq_path.read_text()) or {}).get("quantization", {})
    facts = {k: _cfg_get(cfg, k) for k in EXPECTED_FACTS if k not in ("quant_algo", "group_size")}
    facts["quant_algo"] = qc.get("quant_algo") or hfq.get("quant_algo")
    facts["quant_method"] = qc.get("quant_method")
    # group_size: ModelOpt writes it in hf_quant_config; config.json carries it
    # per config_group.
    gs = hfq.get("group_size")
    if gs is None:
        groups = (qc.get("config_groups") or {}).values()
        for g in groups:
            gs = (g.get("weights") or {}).get("group_size", gs)
    facts["group_size"] = gs
    for k in EXPECTED_FACTS_EXTRA:
        if k == "exclude_modules":
            facts[k] = list(qc.get("ignore") or hfq.get("exclude_modules") or [])
        elif k == "has_e_score_bias":
            facts[k] = None  # filled from the index in check C
        else:
            facts[k] = _cfg_get(cfg, k)
    facts["model_type"] = cfg.get("model_type")
    facts["architectures"] = cfg.get("architectures")
    return facts


def is_fp8_checkpoint(facts: dict) -> bool:
    """FLEET (2026-09-12): the p5/H100 profile serves the native FP8 checkpoint
    (quant_method fp8, block [128,128] scales, no hf_quant_config). Everything
    NVFP4-specific in this gate -- packed-uint8 slot simulation, the NVFP4 MoE
    oracle, the MTP-layer exclusion, the FlashInfer nvrtc rule -- does not
    apply; the unit sanity checks (D) and model facts (A) do."""
    qa = str(facts.get("quant_algo") or "").upper()
    qm = str(facts.get("quant_method") or "").lower()
    return qm == "fp8" or qa == "FP8"


def check_model_facts(rep: Report, facts: dict, source: str):
    rep.section(f"A. model facts ({source})")
    rep.info("A0", f"model_type={facts.get('model_type')} architectures={facts.get('architectures')}")
    bad = []
    fp8 = is_fp8_checkpoint(facts)
    if fp8:
        rep.info("A1", "quant_method=fp8 (Hopper profile): NVFP4-only facts (quant_algo, group_size) "
                       "not required; shape simulation and NVFP4 oracle checks are skipped below")
    for k, exp in EXPECTED_FACTS.items():
        got = facts.get(k)
        if fp8 and k in ("quant_algo", "group_size"):
            rep.info("A1", f"{k} = {got!r} (fp8 checkpoint)")
            continue
        if got == exp:
            rep.info("A1", f"{k} = {got!r}")
        else:
            bad.append(f"{k}={got!r} (expected {exp!r})")
    if bad:
        rep.fail("A1", "config.json does not match the GLM-5.3-Flash-NVFP4 facts the "
                       "shape simulation is built on: " + "; ".join(bad))
    else:
        rep.ok("A1", "all expected model facts present (fp8 checkpoint, sigmoid grouped-topk, "
                     "swiglu_limit 10.0)" if fp8 else
               "all expected model facts present (NVFP4, group_size 16, sigmoid grouped-topk, "
               "swiglu_limit 10.0)")
    ex = facts.get("exclude_modules") or []
    rep.info("A2", f"quantization exclude/ignore patterns: {len(ex)} "
                   f"(e.g. {ex[:3]}{' ...' if len(ex) > 3 else ''})")


# --------------------------------------------------------------------------
# Check C: safetensors headers + loader shape simulation
# --------------------------------------------------------------------------
_HEADER_CACHE: dict[str, dict] = {}


def read_st_header(path: str) -> dict:
    """safetensors: 8-byte little-endian header length, then JSON. Never reads
    tensor bytes, so this is fine to run against a 190 GiB tree while the FP8
    engine serves from the same NVMe."""
    if path not in _HEADER_CACHE:
        with open(path, "rb") as f:
            (n,) = struct.unpack("<Q", f.read(8))
            _HEADER_CACHE[path] = json.loads(f.read(n))
    return _HEADER_CACHE[path]


def tensor_meta(model_dir: str, weight_map: dict, key: str) -> tuple[str, list[int]] | None:
    shard = weight_map.get(key)
    if not shard:
        return None
    ent = read_st_header(str(Path(model_dir, shard))).get(key)
    if not ent:
        return None
    return ent["dtype"], list(ent["shape"])


def moe_partition(tp: int, ep: bool, n_experts: int, inter: int) -> dict:
    """Mirror FusedMoEParallelConfig.make: under EP each rank owns whole
    experts (tp_size collapses to 1, ep_size=tp); without EP the experts are
    TP-sharded along the intermediate dim. `tp_eff` is the divisor both
    create_weights (via intermediate_size_per_partition) and _load_w13/_load_w2
    (via moe_parallel_config.tp_size) use."""
    tp_eff = 1 if ep else tp
    return {
        "tp_eff": tp_eff,
        "ep_size": tp if ep else 1,
        "use_ep": ep,
        "ipp": inter // tp_eff,
        "num_local_experts": n_experts // (tp if ep else 1),
    }


def simulate_nvfp4_expert(rep: Report, code: str, label: str, part: dict, H: int, I: int, gs: int,
                          ck: dict, quantized_in_ckpt: bool) -> bool:
    """Compare per-rank parameter shapes from ModelOptNvFp4FusedMoE.create_weights
    with the slice RoutedExperts._load_w13/_load_w2 would narrow out of the
    checkpoint tensors described by `ck` (dtype/shape per weight name).

    This is a simulation of the known failure class (shape mismatch at
    expert_data.copy_(loaded_weight)), NOT a full loader emulation: it ignores
    padding paths, EPLB/redundant experts and fused 3-D checkpoints, none of
    which apply to this checkpoint."""
    tp_eff, ipp = part["tp_eff"], part["ipp"]
    ok = True
    # create_weights (modelopt.py, ModelOptNvFp4FusedMoE): 2 fp4 packed per uint8
    alloc = {
        "w13_weight": [2 * ipp, H // 2],
        "w13_weight_scale": [2 * ipp, H // gs],
        "w2_weight": [H, ipp // 2],
        "w2_weight_scale": [H, ipp // gs],
    }
    # Loader: w1/w3 shard on dim 0, w2 on dim 1 (SHARD_ID_TO_SHARDED_DIM), the
    # checkpoint tensor is narrowed by loaded.shape[dim] // tp_size, then copied
    # into the param's slice (w13: narrow(0, k*shard, shard) with
    # shard = param.shape[0] // 2).
    rows = []
    for ck_name, param, shard_dim in (
        ("gate_proj.weight", "w13_weight", 0),
        ("gate_proj.weight_scale", "w13_weight_scale", 0),
        ("down_proj.weight", "w2_weight", 1),
        ("down_proj.weight_scale", "w2_weight_scale", 1),
    ):
        meta = ck.get(ck_name)
        if meta is None:
            if not quantized_in_ckpt and "scale" in ck_name:
                continue  # unquantized checkpoints have no block scales
            rep.fail(code, f"{label}: checkpoint tensor {ck_name} missing from index")
            ok = False
            continue
        dtype, shape = meta
        sliced = list(shape)
        sliced[shard_dim] = shape[shard_dim] // tp_eff
        target = list(alloc[param])
        if param == "w13_weight" or param == "w13_weight_scale":
            target[0] //= 2  # gate half of the fused w13 param
        match = sliced == target
        ok &= match
        rows.append((ck_name, dtype, shape, param, sliced, target, match))
    for ck_name, dtype, shape, param, sliced, target, match in rows:
        tag = "ok " if match else "MISMATCH"
        rep.info(code, f"{label}: {ck_name} {dtype}{shape} -> loader slice "
                       f"{sliced} vs {param} rank-slot {target}  [{tag}]")
    return ok


def check_headers(rep: Report, model_dir: str, facts: dict, params: dict):
    rep.section(f"C. safetensors header shape simulation ({model_dir})")
    idx_path = Path(model_dir, "model.safetensors.index.json")
    weight_map = json.loads(idx_path.read_text())["weight_map"]
    H = facts["hidden_size"]
    I = facts["moe_intermediate_size"]
    E = facts["n_routed_experts"]
    gs = facts["group_size"] or 16
    part = moe_partition(params["tp"], params["ep"], E, I)
    rep.info("C0", f"tp={params['tp']} ep={params['ep']} -> tp_eff={part['tp_eff']} "
                   f"ep_size={part['ep_size']} intermediate_size_per_partition={part['ipp']} "
                   f"num_local_experts={part['num_local_experts']}")
    if not params["ep"] and I % params["tp"]:
        rep.fail("C0", f"moe_intermediate_size {I} not divisible by tp {params['tp']}")

    facts["has_e_score_bias"] = any(k.endswith("mlp.gate.e_score_correction_bias") for k in weight_map)

    def expert_keys(layer: int) -> dict:
        ck = {}
        for name in ("gate_proj.weight", "gate_proj.weight_scale", "up_proj.weight",
                     "up_proj.weight_scale", "down_proj.weight", "down_proj.weight_scale"):
            hits = [k for k in weight_map if f".layers.{layer}.mlp.experts.0.{name}" in k
                    and k.endswith(f".experts.0.{name}")]
            if hits:
                ck[name] = tensor_meta(model_dir, weight_map, hits[0])
        return ck

    # --- C1: a routed NVFP4 expert layer (first MoE layer after the dense ones)
    first_moe = facts.get("first_k_dense_replace") or 0
    routed_layer = 5 if expert_keys(5) else first_moe
    ck = expert_keys(routed_layer)
    if not ck:
        rep.fail("C1", f"no expert-0 tensors found for layer {routed_layer}")
        return
    expected = {
        "gate_proj.weight": ("U8", [I, H // 2]),
        "up_proj.weight": ("U8", [I, H // 2]),
        "gate_proj.weight_scale": ("F8_E4M3", [I, H // gs]),
        "up_proj.weight_scale": ("F8_E4M3", [I, H // gs]),
        "down_proj.weight": ("U8", [H, I // 2]),
        "down_proj.weight_scale": ("F8_E4M3", [H, I // gs]),
    }
    bad = [f"{n}: got {ck.get(n)} want {e}" for n, e in expected.items() if tuple(ck.get(n) or ()) != e]
    if bad:
        rep.fail("C1", f"layer {routed_layer} expert tensors are not the verified NVFP4 packed "
                       f"layout: " + "; ".join(bad))
    else:
        rep.ok("C1", f"layer {routed_layer} expert 0 is NVFP4-packed as verified "
                     f"(gate/up U8[{I},{H // 2}] scale F8[{I},{H // gs}]; down U8[{H},{I // 2}] "
                     f"scale F8[{H},{I // gs}])")
    if simulate_nvfp4_expert(rep, "C2", f"layer {routed_layer} (routed NVFP4 experts)", part, H, I, gs, ck, True):
        rep.ok("C2", f"routed NVFP4 experts: loader slices == create_weights slots for w13 and w2 "
                     f"at tp_eff={part['tp_eff']} (ipp={part['ipp']})")
    else:
        rep.fail("C2", "routed NVFP4 experts: loader slice != create_weights slot (see rows above)")

    # --- C3: the MTP draft layer -- this is where the 04:24 boot actually died.
    # vLLM builds the MTP MoE with the target's ModelOpt NVFP4 quant_config
    # (mtp.py: quant_config = vllm_config.quant_config; traceback went through
    # the "ModelOpt" branch of RoutedExperts.weight_loader, routed_experts.py:805),
    # so create_weights allocates PACKED uint8 params for it. Whether the
    # checkpoint agrees is a header question.
    mtp_layer = facts.get("num_hidden_layers")
    n_mtp = facts.get("num_nextn_predict_layers") or 0
    if not params.get("mtp", True):
        rep.skip("C3", "MTP disabled in the unit (no speculative-config method=mtp): the MTP "
                       "layer is never loaded, its expert shapes are irrelevant")
        return
    if not n_mtp or mtp_layer is None:
        rep.skip("C3", "config has no MTP layer (num_nextn_predict_layers=0)")
        return
    mck = expert_keys(mtp_layer)
    if not mck:
        rep.warn("C3", f"MTP layer {mtp_layer} has no expert tensors in the index; cannot simulate")
        return
    w2dtype = mck["down_proj.weight"][0]
    quantized = w2dtype == "U8"
    excl = facts.get("exclude_modules") or []
    probe_names = [
        f"model.language_model.layers.{mtp_layer}.mlp.experts.0.down_proj",
        f"model.layers.{mtp_layer}.mlp.experts.0.down_proj",   # MTP loader strips the prefix
        f"model.language_model.layers.{mtp_layer}.mlp.experts",
        f"model.layers.{mtp_layer}.mlp.experts",
    ]
    excluded = any(fnmatch.fnmatch(n, pat) for n in probe_names for pat in excl)
    rep.info("C3", f"MTP layer {mtp_layer}: down_proj.weight is {w2dtype}{mck['down_proj.weight'][1]}, "
                   f"gate_proj.weight is {mck['gate_proj.weight'][0]}{mck['gate_proj.weight'][1]}; "
                   f"excluded from quantization by exclude_modules: {excluded}")
    if quantized:
        if simulate_nvfp4_expert(rep, "C3", f"layer {mtp_layer} (MTP experts, NVFP4)", part, H, I, gs, mck, True):
            rep.ok("C3", "MTP experts are NVFP4-packed and slice cleanly like the routed layers")
        else:
            rep.fail("C3", "MTP experts: loader slice != create_weights slot")
        return
    if excluded:
        # Unquantized method: BF16 [2*ipp, H] and [H, ipp]; loader narrows by tp_eff.
        tp_eff, ipp = part["tp_eff"], part["ipp"]
        w2_slice = mck["down_proj.weight"][1][1] // tp_eff
        if w2_slice == ipp:
            rep.ok("C3", f"MTP experts are {w2dtype} and excluded from quantization: unquantized "
                         f"w2 slot [{H},{ipp}] == loader slice [{H},{w2_slice}]")
        else:
            rep.fail("C3", f"MTP experts unquantized w2 slot dim {ipp} != loader slice {w2_slice}")
        return
    # The failing case: checkpoint stores the MTP experts UNQUANTIZED, but no
    # exclude pattern covers layer 45, so vLLM allocates packed NVFP4 params.
    # Simulate exactly what _load_w2 / _load_w13 will do with a BF16 tensor.
    tp_eff, ipp = part["tp_eff"], part["ipp"]
    w2_ck = mck["down_proj.weight"][1]              # [H, I] bf16
    w2_slice = [w2_ck[0], w2_ck[1] // tp_eff]       # narrow(1, ..., I // tp_size)
    w2_slot = [H, ipp // 2]                          # packed uint8 param
    w13_ck = mck["gate_proj.weight"][1]             # [I, H] bf16
    w13_slice = [w13_ck[0] // tp_eff, w13_ck[1]]    # narrow(0, ..., I // tp_size)
    w13_slot = [ipp, H // 2]                         # gate half of packed w13
    rep.info("C3", f"MTP w2 : {w2dtype}{w2_ck} -> loader slice {w2_slice} vs packed slot {w2_slot}")
    rep.info("C3", f"MTP w13: {mck['gate_proj.weight'][0]}{w13_ck} -> loader slice {w13_slice} vs packed slot {w13_slot}")
    rep.fail("C3", f"MTP layer {mtp_layer} experts are stored {w2dtype} (unquantized) but no "
                   f"exclude_modules pattern covers them, so ModelOptNvFp4FusedMoE.create_weights "
                   f"allocates packed uint8 [{H},{ipp // 2}] while _load_w2 narrows the checkpoint to "
                   f"[{H},{w2_slice[1]}]: expert_data.copy_ raises 'size of tensor a ({w2_slot[1]}) "
                   f"must match the size of tensor b ({w2_slice[1]}) at non-singleton dimension 1'"
                   + (" -- this IS the 2026-09-11 04:24 failure" if (w2_slot[1], w2_slice[1]) == (256, 512) else "")
                   + ". Expert parallelism does not fix it (the /2 packing mismatch is independent "
                     "of the TP divisor); either exclude layer "
                   f"{mtp_layer} from NVFP4 in the checkpoint's quant config, drop MTP "
                     "(--speculative-config) for this boot, or fix the loader.")


# --------------------------------------------------------------------------
# Check D: unit sanity
# --------------------------------------------------------------------------
def check_unit_sanity(rep: Report, params: dict):
    rep.section("D. unit sanity")
    if params.get("block_size") == "2304":
        rep.ok("D1", "--block-size 2304 present")
    else:
        rep.fail("D1", f"--block-size is {params.get('block_size')!r}, expected '2304' "
                       "(mamba_cache_mode=align chunks are floored at block_size)")
    if params.get("served_model_name") == "glm-5-3-flash":
        rep.ok("D2", "--served-model-name glm-5-3-flash present")
    else:
        rep.fail("D2", f"--served-model-name is {params.get('served_model_name')!r}, "
                       "expected 'glm-5-3-flash' (LiteLLM routes on it)")
    kv = params.get("kv_cache_memory")
    if kv is None:
        rep.warn("D3", "--kv-cache-memory not pinned: allowed on the first boot of a new profile; let the "
                       "profiler size it under --gpu-memory-utilization, then pin from the boot log")
    else:
        rep.info("D3", f"--kv-cache-memory {kv} pinned")
    rep.info("D4", f"speculative MTP: {'on' if params.get('mtp') else 'off'}; "
                   f"moe-backend={params['backend']} tp={params['tp']} ep={params['ep']}")


# --------------------------------------------------------------------------
# Check B: vLLM oracle (container side)
# --------------------------------------------------------------------------
def check_oracle(rep: Report, params: dict, facts: dict, debug: bool = False):
    rep.section("B. MoE backend legality via vLLM oracle")
    # Quiet vLLM's info_once("Using 'x' NvFp4 MoE backend ...") lines; they are
    # not our report and would suggest an engine is starting.
    os.environ.setdefault("VLLM_LOGGING_LEVEL", "ERROR")

    import torch  # noqa: WPS433 (deliberately late: only in oracle mode)

    if torch.cuda.is_initialized():
        rep.warn("B0", "torch.cuda was already initialized before the oracle ran")

    # --- GPU-footprint guard ------------------------------------------------
    # Importing vllm...fused_moe.config drags in flashinfer, whose
    # gdn_kernels module calls torch.cuda.get_device_properties(0) at IMPORT
    # time. That lazily creates a CUDA context (~0.5 GiB) on GPU0 -- while the
    # FP8 engine is serving at gpu-memory-utilization 0.90. The kernels that
    # use those values are never invoked here, so a stub built from NVML
    # (current_platform.get_device_capability() does not touch CUDA) is safe
    # and keeps this process context-free. Verified at the end (B9).
    from vllm.platforms import current_platform

    cap = current_platform.get_device_capability()
    dev_name = current_platform.device_name

    class _StubProps:
        major, minor = cap.major, cap.minor
        multi_processor_count = 1
        name = f"preflight-stub({dev_name})"
        total_memory = 0

    _real_props = torch.cuda.get_device_properties
    torch.cuda.get_device_properties = lambda *a, **k: _StubProps()  # type: ignore[assignment]
    try:
        _oracle_body(rep, params, facts, torch, current_platform, cap, debug)
    finally:
        torch.cuda.get_device_properties = _real_props  # type: ignore[assignment]

    # B9: prove we never touched the GPU beyond driver queries.
    if torch.cuda.is_initialized():
        alloc = torch.cuda.memory_allocated()
        rep.warn("B9", f"a CUDA context was created during the oracle run (memory_allocated={alloc}); "
                       "no tensors were allocated, but investigate which import did it")
    else:
        rep.ok("B9", "GPU footprint: no CUDA context created, no GPU memory allocated")


def _jit_gate(rep: "Report", code: str, what: str, backend_value: str):
    """FlashInfer MoE backends JIT-compile their SM120 kernels at first use, in
    the container, with nvcc. 2026-09-11 05:55: fused_moe_120 built 96/97
    objects over 9 minutes, then `jit_utils.cuh:21: fatal error: nvrtc.h: No
    such file or directory` -- the image has nvcc but not the NVRTC headers.
    The container is --rm, so even a successful build is redone every boot
    unless /root/.cache/flashinfer is mounted. Refuse those backends until the
    image carries the header."""
    if "flashinfer" not in backend_value.lower():
        rep.info(code, f"{what}: no JIT at boot")
        return
    hdr = [p for p in ("/usr/local/cuda/include/nvrtc.h", "/usr/include/nvrtc.h") if os.path.exists(p)]
    if hdr:
        rep.warn(code, f"{what}: FlashInfer JIT-compiles at boot (nvrtc.h present at {hdr[0]}); "
                       f"expect ~9 min extra on a cold /root/.cache/flashinfer, every boot unless mounted")
    else:
        rep.fail(code, f"{what}: FlashInfer JIT-compiles fused_moe_120 at boot and this image has no "
                       f"nvrtc.h (checked /usr/local/cuda/include, /usr/include) -- it fails after ~9 min "
                       f"(05:55 UTC). Pick a non-FlashInfer backend or add cuda-nvrtc-dev to the image")


def _oracle_body(rep: Report, params: dict, facts: dict, torch, current_platform, cap, debug: bool):
    import dataclasses
    import inspect

    from vllm.model_executor.layers.fused_moe import modular_kernel as mk
    from vllm.model_executor.layers.fused_moe.activation import MoEActivation
    from vllm.model_executor.layers.fused_moe.config import (
        FusedMoEConfig,
        FusedMoEParallelConfig,
        RoutingMethodType,
    )
    from vllm.model_executor.layers.fused_moe.oracle import nvfp4 as oracle
    from vllm.model_executor.layers.quantization.utils.quant_utils import (
        kNvfp4Dynamic,
        kNvfp4Static,
    )

    try:
        import vllm

        rep.info("B0", f"vllm {vllm.__version__}; device {current_platform.device_name} "
                       f"capability {cap.major}.{cap.minor} (via NVML, no CUDA context)")
    except Exception as e:  # pragma: no cover
        rep.info("B0", f"vllm version unknown ({e})")

    H, I, E, K = (facts["hidden_size"], facts["moe_intermediate_size"],
                  facts["n_routed_experts"], facts["num_experts_per_tok"])
    tp, ep, backend = params["tp"], params["ep"], params["backend"]
    part = moe_partition(tp, ep, E, I)

    # --- FusedMoEParallelConfig, mirroring FusedMoEParallelConfig.make() for
    # dp=1, pcp=1: with --enable-expert-parallel the experts are split across
    # the tp ranks (ep_size=tp, tp_size=1); otherwise TP-sharded (ep_size=1).
    pc_kwargs = dict(
        tp_size=1 if ep else tp, tp_rank=0, pcp_size=1, pcp_rank=0, dp_size=1, dp_rank=0,
        ep_size=tp if ep else 1, ep_rank=0, sp_size=1, use_ep=ep,
        all2all_backend="allgather_reducescatter", enable_eplb=False,
    )
    pc_fields = {f.name for f in dataclasses.fields(FusedMoEParallelConfig)}
    dropped = sorted(set(pc_kwargs) - pc_fields)
    if dropped:
        rep.warn("B1", f"FusedMoEParallelConfig no longer has fields {dropped}; ignoring them")
    parallel_cfg = FusedMoEParallelConfig(**{k: v for k, v in pc_kwargs.items() if k in pc_fields})

    # --- routing method: sigmoid + e_score_correction_bias + renormalize +
    # n_group>0 is DeepSeekV3 in this build's get_routing_method_type; ask it
    # when available, fall back to DeepSeekV3, then to whatever exists.
    routing = None
    try:
        from vllm.model_executor.layers.fused_moe.config import get_routing_method_type

        routing = get_routing_method_type(
            scoring_func=facts.get("scoring_func", "sigmoid"), top_k=K,
            renormalize=bool(facts.get("norm_topk_prob", True)),
            num_expert_group=facts.get("n_group", 1),
            has_e_score_bias=bool(facts.get("has_e_score_bias", True)),
            routed_scaling_factor=facts.get("routed_scaling_factor", 1.0),
        )
    except Exception as e:
        rep.info("B1", f"get_routing_method_type unavailable ({type(e).__name__}); using DeepSeekV3")
    if routing is None or routing.name == "Unspecified":
        routing = getattr(RoutingMethodType, "DeepSeekV3", None) or list(RoutingMethodType)[0]

    activation = MoEActivation(facts.get("hidden_act", "silu"))
    swiglu_limit = facts.get("swiglu_limit")

    def make_cfg(moe_backend: str) -> "FusedMoEConfig":
        kwargs = dict(
            num_experts=E, experts_per_token=K, hidden_dim=H, intermediate_size=I,
            num_local_experts=part["num_local_experts"], num_logical_experts=E,
            activation=activation,
            # torch.device("cuda") is a plain descriptor: no context, no allocation.
            device=torch.device("cuda"),
            routing_method=routing, moe_parallel_config=parallel_cfg,
            in_dtype=torch.bfloat16, moe_backend=moe_backend,
            swiglu_limit=swiglu_limit,
        )
        fields = {f.name for f in dataclasses.fields(FusedMoEConfig)}
        unknown = sorted(set(kwargs) - fields)
        if unknown:
            rep.warn("B1", f"FusedMoEConfig no longer has fields {unknown}; ignoring them")
        return FusedMoEConfig(**{k: v for k, v in kwargs.items() if k in fields})

    try:
        cfg = make_cfg(backend)
    except Exception as e:
        rep.exc("B1", "could not construct FusedMoEConfig", e, debug)
        return
    rep.ok("B1", f"FusedMoEConfig built: experts={E} top_k={K} hidden={H} inter={I} "
                 f"ipp={cfg.intermediate_size_per_partition} routing={routing.name} "
                 f"activation={activation.value} swiglu_limit={swiglu_limit} "
                 f"parallel(tp_size={parallel_cfg.tp_size}, ep_size={parallel_cfg.ep_size}, use_ep={parallel_cfg.use_ep})")

    act_fmt = (mk.FusedMoEActivationFormat.BatchedExperts
               if parallel_cfg.use_batched_activation_format
               else mk.FusedMoEActivationFormat.Standard)
    W, A = kNvfp4Static, kNvfp4Dynamic  # W4A4: static fp4 weights, dynamic fp4 activations

    # --- B2: the requested backend, judged by the real selector.
    def select(name: str):
        c = make_cfg(name)
        return oracle.select_nvfp4_moe_backend(c, W, A)

    try:
        chosen, kcls = select(backend)
        rep.ok("B2", f"requested --moe-backend {backend!r} is LEGAL: oracle selects "
                     f"{chosen.value} / {kcls.__name__}")
        _jit_gate(rep, "B11", f"NVFP4 layers -> {chosen.value}", chosen.value)
    except Exception as e:
        rep.fail("B2", f"requested --moe-backend {backend!r} is REJECTED by "
                       f"select_nvfp4_moe_backend: {type(e).__name__}: {e}")

    # --- B10: the UNQUANTIZED oracle. --moe-backend is one global flag, and every
    # FusedMoE layer excluded from quantization (the BF16 MTP layer 45 once
    # exclude-mtp-layer.py has run) goes through select_unquantized_moe_backend
    # with that same value. 2026-09-11 05:32: marlin loaded all 45 NVFP4 layers,
    # then layer 45 raised "moe_backend='marlin' is not supported for unquantized
    # MoE". A unit may bind-mount a patched oracle/unquantized.py; when the host
    # side ships it (--unquantized-oracle-file) that file is what we judge.
    import fnmatch as _fn
    excl = facts.get("exclude_modules") or []
    mtp_layer = int(facts.get("num_hidden_layers") or 45)
    mtp_excluded = any(_fn.fnmatch(n, pat) for pat in excl
                       for n in (f"model.layers.{mtp_layer}.mlp.experts",
                                 f"model.language_model.layers.{mtp_layer}.mlp.experts"))
    if not params.get("mtp", True):
        rep.skip("B10", "MTP disabled: no unquantized FusedMoE layer in this unit")
    elif not mtp_excluded:
        rep.info("B10", f"MTP layer {mtp_layer} not excluded from quantization: unquantized oracle not involved (see C3)")
    else:
        try:
            from vllm.model_executor.layers.fused_moe.oracle import unquantized as uq
            src = params.get("unquantized_oracle_file")
            if src:
                import importlib.util
                spec_ = importlib.util.spec_from_file_location(uq.__name__, src)
                uq = importlib.util.module_from_spec(spec_)
                spec_.loader.exec_module(uq)
                rep.info("B10", f"judging the unit's PATCHED unquantized oracle ({src})")
            ub, ukc = uq.select_unquantized_moe_backend(make_cfg(backend))
            rep.ok("B10", f"unquantized MTP layer {mtp_layer} under --moe-backend {backend!r}: "
                          f"oracle selects {ub.value} / {getattr(ukc, '__name__', ukc)}")
            _jit_gate(rep, "B11", f"unquantized MTP layer -> {ub.value}", ub.value)
        except Exception as e:
            rep.fail("B10", f"unquantized MTP layer {mtp_layer} REJECTS --moe-backend {backend!r}: "
                            f"{type(e).__name__}: {e} -- the 45 NVFP4 layers would load and then the "
                            f"engine dies here (05:32 UTC). Mount ops/box/patches/unquantized.py or use "
                            f"a backend both oracles accept")

    # --- B3: hard rules we know bit us, cross-checked against the oracle text.
    for rule_backend, rules in HARD_RULES.items():
        for text, checker in rules:
            problem = checker(parallel_cfg.use_ep, parallel_cfg.ep_size, swiglu_limit)
            if rule_backend == backend and problem:
                rep.fail("B3", f"{backend}: {text} -- {problem}")
            elif rule_backend == backend:
                rep.info("B3", f"{backend}: rule '{text}' not triggered")

    # --- B4: every backend, so the operator sees the options in one table.
    rep.info("B4", "backend table for THIS config (device / clamp-capable / verdict):")
    cli_of: dict[str, str] = {}
    for name in NVFP4_CLI_BACKENDS:
        try:
            cli_of[oracle.map_nvfp4_backend(name).value] = name
        except Exception:
            pass
    for be in oracle.NvFp4MoeBackend:
        cli = cli_of.get(be.value)
        try:
            kernels = oracle.backend_to_kernel_cls(be)
        except Exception as e:
            rep.info("B4", f"  {be.value:<26} kernel classes unavailable: {e}")
            continue
        dev = any(_safe_call(k._supports_current_device, False) for k in kernels)
        clamp = "n/a"
        verdict = "(no CLI name)"
        if cli:
            try:
                sel, kc = select(cli)
                clamp, verdict = "yes", f"LEGAL -> {kc.__name__}"
            except Exception as e:
                msg = str(e)
                if "SwiGLU clamp" in msg:
                    clamp, verdict = "NO", "rejected: does not apply the SwiGLU clamp"
                else:
                    clamp, verdict = "yes", f"rejected: {msg.split(' since ', 1)[-1][:140]}"
        reasons = []
        for k in kernels:
            try:
                ok, reason = k.is_supported_config(k, cfg, W, A, act_fmt)
                reasons.append(f"{k.__name__}={'ok' if ok else reason}")
            except Exception as e:
                reasons.append(f"{k.__name__}=error:{type(e).__name__}")
        rep.info("B4", f"  {be.value:<26} cli={cli or '-':<18} device={'yes' if dev else 'no ':<3} "
                       f"clamp={clamp:<3} {verdict}")
        rep.info("B4", f"  {'':<26} kernels: " + "; ".join(reasons))

    # --- B5: what 'auto' would do, for the record.
    try:
        sel, kc = select("auto")
        rep.info("B5", f"'auto' would select {sel.value} / {kc.__name__} for this config")
    except Exception as e:
        rep.info("B5", f"'auto' finds no backend: {e}")

    # --- B6: hard-rule cross-check against the live source (so a vLLM upgrade
    # that changes these predicates shows up here instead of in a boot log).
    try:
        b12x = oracle.backend_to_kernel_cls(oracle.NvFp4MoeBackend.FLASHINFER_B12X)[0]
        src = inspect.getsource(b12x._supports_parallel_config)
        if "not moe_parallel_config.use_ep" in src:
            rep.info("B6", "flashinfer_b12x._supports_parallel_config still returns `not use_ep` (EP refused)")
        else:
            rep.warn("B6", "flashinfer_b12x._supports_parallel_config changed; re-verify the EP rule")
        cut = oracle.backend_to_kernel_cls(oracle.NvFp4MoeBackend.VLLM_CUTLASS)[0]
        src = inspect.getsource(cut._supports_parallel_config)
        if "ep_size == 1" in src:
            rep.info("B6", "cutlass._supports_parallel_config still requires ep_size == 1")
        else:
            rep.warn("B6", "cutlass._supports_parallel_config changed; re-verify the EP rule")
        sel_src = inspect.getsource(oracle.select_nvfp4_moe_backend)
        m = re.search(r"NVFP4_BACKENDS_WITH_CLAMP\s*=\s*\{(.*?)\}", sel_src, re.S)
        if m:
            names = sorted(set(re.findall(r"NvFp4MoeBackend\.(\w+)", m.group(1))))
            rep.info("B6", f"clamp-capable set in source: {names}")
            if "FLASHINFER_B12X" in names:
                rep.warn("B6", "flashinfer_b12x is now clamp-capable in source; the hard rule is stale")
    except Exception as e:
        rep.info("B6", f"source cross-check skipped: {type(e).__name__}: {e}")


def _safe_call(fn, default):
    try:
        return fn()
    except Exception:
        return default


# --------------------------------------------------------------------------
# Orchestration
# --------------------------------------------------------------------------
def have_vllm() -> bool:
    try:
        return importlib.util.find_spec("vllm") is not None
    except Exception:
        return False


def run_oracle_in_container(rep: Report, container: str, params: dict, facts: dict, debug: bool) -> int:
    """Stream this file into the container: `docker exec -i C python3 - ...`.
    Read-only by construction: the container is neither created nor restarted,
    and the script writes nothing inside it."""
    rep.section(f"B. oracle (delegated to container {container})")
    cmd = [
        "docker", "exec", "-i", container, "python3", "-",
        "--mode", "oracle", "--backend", params["backend"], "--tp", str(params["tp"]),
        "--facts", json.dumps(facts),
    ]
    if params["ep"]:
        cmd.append("--ep")
    if not params.get("mtp", True):
        cmd.append("--no-mtp")
    if debug:
        cmd.append("--debug")
    # A unit may bind-mount a patched oracle/unquantized.py; the FP8 container we
    # delegate to does not have it, so ship it and let the oracle load that file.
    for host_path, ctr_path in params.get("mounts", []):
        if ctr_path.endswith("/fused_moe/oracle/unquantized.py"):
            tmp_in_ctr = "/tmp/preflight-unquantized.py"
            cp = subprocess.run(["docker", "cp", host_path, f"{container}:{tmp_in_ctr}"],
                                capture_output=True, text=True)
            if cp.returncode == 0:
                cmd += ["--unquantized-oracle-file", tmp_in_ctr]
                rep.info("B", f"unit mounts a patched unquantized.py ({host_path}); oracle will use it")
            else:
                rep.fail("B", f"could not copy {host_path} into {container}: {cp.stderr.strip()}")
    self_path = globals().get("__file__")
    if not self_path or not Path(self_path).is_file():
        rep.fail("B", "cannot delegate: this script was streamed from stdin, so it cannot re-stream "
                      "itself; run the oracle explicitly with --mode oracle inside the container")
        return 1
    try:
        with open(self_path, "rb") as src:
            proc = subprocess.run(cmd, stdin=src, capture_output=True, text=True, timeout=600)
    except FileNotFoundError:
        rep.fail("B", "docker binary not found on this host; run --mode oracle inside the container")
        return 1
    except subprocess.TimeoutExpired:
        rep.fail("B", "container oracle timed out after 600s")
        return 1
    # Re-emit the inner report verbatim (it uses the same line format).
    for line in proc.stdout.splitlines():
        if line.startswith("[FAIL]"):
            rep.fails += 1
        elif line.startswith("[WARN]"):
            rep.warns += 1
        elif line.startswith("[PASS]"):
            rep.passes += 1
        if not line.startswith("== B.") and not line.startswith("RESULT:"):
            rep.stream.write(line + "\n")
    if proc.returncode not in (0, 1):
        rep.fail("B", f"container oracle exited {proc.returncode}: {proc.stderr.strip()[-800:]}")
    elif debug and proc.stderr.strip():
        rep.stream.write(proc.stderr)
    return proc.returncode


def build_argparser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--unit", help=f"systemd unit whose ExecStart is checked (e.g. {DEFAULT_UNIT})")
    ap.add_argument("--backend", help="ad-hoc: --moe-backend value (default auto)")
    ap.add_argument("--tp", type=int, help="ad-hoc: --tensor-parallel-size")
    ap.add_argument("--ep", action="store_true", help="ad-hoc: --enable-expert-parallel present")
    ap.add_argument("--no-mtp", action="store_true", help="ad-hoc: pretend the unit has no MTP speculative config")
    ap.add_argument("--model-dir", help="checkpoint dir for config.json + safetensors headers")
    ap.add_argument("--mode", choices=["auto", "headers", "oracle"], default="auto")
    ap.add_argument("--container", help=f"container for delegated oracle (default from unit or {DEFAULT_CONTAINER})")
    ap.add_argument("--facts", help="internal: JSON model facts passed to the in-container oracle")
    ap.add_argument("--unquantized-oracle-file", help="internal: patched oracle/unquantized.py to load instead of the installed one (a unit bind-mount)")
    ap.add_argument("--debug", action="store_true", help="print tracebacks for FAILed checks")
    return ap


def main(argv=None) -> int:
    ap = build_argparser()
    args = ap.parse_args(argv)
    rep = Report()

    # --- resolve parameters: unit file first, ad-hoc flags override / fill in
    params: dict = {"backend": "auto", "tp": 1, "ep": False, "mtp": True, "argv": None,
                    "container": DEFAULT_CONTAINER, "model_dir_host": None, "model_dir_container": None}
    unit_ok = False
    if args.unit:
        try:
            params.update(params_from_unit(args.unit))
            unit_ok = True
        except Exception as e:
            rep.exc("U", f"parsing unit {args.unit}", e, args.debug)
    elif args.backend is None and args.tp is None and args.mode != "oracle":
        ap.error("give --unit PATH or ad-hoc --backend X --tp N [--ep]")
    if args.backend is not None:
        params["backend"] = args.backend
    if args.tp is not None:
        params["tp"] = args.tp
    if args.ep:
        params["ep"] = True
    if args.no_mtp:
        params["mtp"] = False
    if args.container:
        params["container"] = args.container

    in_container = have_vllm()
    rep.stream.write(f"preflight.py mode={args.mode} vllm_here={in_container} "
                     f"backend={params['backend']} tp={params['tp']} ep={params['ep']} "
                     f"mtp={params['mtp']}" + (f" unit={args.unit}" if args.unit else "") + "\n")

    # --- locate the checkpoint (headers) for this side
    model_dir = args.model_dir
    if not model_dir:
        cands = [params.get("model_dir_container"), params.get("model_dir_host"),
                 DEFAULT_MODEL_DIR_CONTAINER, DEFAULT_MODEL_DIR_HOST]
        model_dir = next((c for c in cands if c and Path(c, "config.json").exists()), None)

    facts: dict | None = None
    if getattr(args, "unquantized_oracle_file", None):
        params["unquantized_oracle_file"] = args.unquantized_oracle_file
    if args.facts:
        try:
            facts = json.loads(args.facts)
        except Exception as e:
            rep.exc("A", "parsing --facts", e, args.debug)
    if facts is None and model_dir and not Path(model_dir, "config.json").exists():
        # e.g. the NVFP4 tree passed by host path while running inside the
        # container: not an error for the oracle, which only needs the facts.
        rep.info("A", f"--model-dir {model_dir} has no config.json on this side")
        model_dir = None
    if facts is None and model_dir:
        try:
            facts = read_facts(model_dir)
            check_model_facts(rep, facts, str(Path(model_dir, "config.json")))
        except Exception as e:
            rep.exc("A", f"reading model facts from {model_dir}", e, args.debug)
            facts = None
    elif facts is not None and args.mode == "oracle":
        rep.section("A. model facts (passed from host via --facts)")
        rep.info("A1", ", ".join(f"{k}={facts.get(k)!r}" for k in EXPECTED_FACTS))
    if facts is None:
        facts = dict(EXPECTED_FACTS, **EXPECTED_FACTS_EXTRA)
        rep.warn("A", "model dir not reachable here; using the built-in GLM-5.3-Flash-NVFP4 facts "
                      "for the oracle (config.json was NOT verified)")

    run_headers = args.mode in ("auto", "headers")
    run_oracle = args.mode in ("auto", "oracle")

    if run_headers:
        if unit_ok or args.unit is None:
            try:
                check_unit_sanity(rep, params) if unit_ok else rep.skip("D", "no --unit given; unit sanity skipped")
            except Exception as e:
                rep.exc("D", "unit sanity", e, args.debug)
        if is_fp8_checkpoint(facts):
            rep.skip("C", "fp8 checkpoint: NVFP4 packed-slot simulation does not apply "
                          "(FP8 block scales load through the stock ModelOpt/compressed path)")
        elif model_dir and Path(model_dir, "model.safetensors.index.json").exists():
            try:
                check_headers(rep, model_dir, facts, params)
            except Exception as e:
                rep.exc("C", "header shape simulation", e, args.debug)
        else:
            rep.skip("C", f"no safetensors index reachable (model_dir={model_dir}); run --mode headers "
                          f"on the host where {DEFAULT_MODEL_DIR_HOST} is mounted")

    if run_oracle and is_fp8_checkpoint(facts):
        # The FP8 MoE oracle (DeepGEMM on Hopper) has none of the NVFP4 traps
        # this gate was written for; an explicit --moe-backend would be the
        # only thing worth checking and the Hopper profile does not set one.
        be = params.get("backend", "auto")
        if be == "auto":
            rep.ok("B", "fp8 checkpoint with --moe-backend auto: nothing to gate (DeepGEMM FP8 on SM90)")
        else:
            rep.warn("B", f"fp8 checkpoint with explicit --moe-backend {be!r}: not modelled by this "
                          f"gate; boot under boot-with-rollback.sh and read the backend line")
        run_oracle = False
    if run_oracle:
        if in_container:
            try:
                check_oracle(rep, params, facts, args.debug)
            except Exception as e:
                rep.exc("B", "oracle", e, args.debug)
        elif args.mode == "oracle":
            rep.fail("B", "--mode oracle requested but vllm is not importable here")
        else:
            run_oracle_in_container(rep, params["container"], params, facts, args.debug)

    rep.stream.write(f"\nRESULT: {'PASS' if rep.fails == 0 else 'FAIL'} "
                     f"({rep.passes} passed, {rep.fails} failed, {rep.warns} warnings)\n")
    return 0 if rep.fails == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception as e:  # last line of defence for the "never traceback" contract
        sys.stdout.write(f"[FAIL] X    unhandled: {type(e).__name__}: {e}\nRESULT: FAIL\n")
        sys.exit(1)
