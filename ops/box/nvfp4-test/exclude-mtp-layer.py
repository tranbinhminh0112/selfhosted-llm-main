#!/usr/bin/env python3
"""exclude-mtp-layer.py -- mark the MTP draft layer as unquantized in a ModelOpt NVFP4 checkpoint.

WHY: nvidia/GLM-5.3-Flash-NVFP4 stores layer 45 (the MTP head, num_nextn_predict_layers=1)
in BF16 -- down_proj [4096,2048] BF16, no scales -- but its quantization config only
excludes layers 0..44's self_attn/gate/shared_experts. vLLM therefore builds NVFP4 expert
params for layer 45 (packed uint8 [4096, ipp//2]) and the loader narrows the BF16 tensor to
[4096, 2048//tp]: "size of tensor a (256) must match b (512)" at TP=4 (2026-09-11 04:24),
and 1024 vs 2048 under EP. It is a factor-2 packing mismatch, so expert parallelism cannot
help; excluding the whole layer makes vLLM use the unquantized FusedMoE/Linear methods for
it, which is exactly what the tensors are. FP8 boots because its layer 45 is FP8 like the rest.

Config-only, idempotent, keeps <file>.orig. Applies to both files vLLM may read:
  config.json           quantization_config.ignore
  hf_quant_config.json  quantization.exclude_modules

Both spellings are added: the checkpoint names weights model.language_model.layers.45.*,
but vLLM's MTP module is built under prefix model.layers.45 (mtp.py strips the
"language_model." segment) and ModelOpt's is_layer_excluded fnmatches the MODULE prefix.
An extra pattern that matches nothing is harmless.

  python3 exclude-mtp-layer.py /opt/dlami/nvme/glm-5-3-flash-nvfp4 [--layer 45] [--check]
"""
import argparse, json, os, shutil, sys

ap = argparse.ArgumentParser()
ap.add_argument("model_dir")
ap.add_argument("--layer", type=int, default=None, help="MTP layer index; default = num_hidden_layers")
ap.add_argument("--check", action="store_true", help="report only, change nothing")
a = ap.parse_args()

cfg_path = os.path.join(a.model_dir, "config.json")
hfq_path = os.path.join(a.model_dir, "hf_quant_config.json")
cfg = json.load(open(cfg_path))
text = cfg.get("text_config", cfg)
layer = a.layer if a.layer is not None else int(text["num_hidden_layers"])
nextn = int(text.get("num_nextn_predict_layers", 0))
if nextn == 0:
    sys.exit(f"config has num_nextn_predict_layers=0: no MTP layer to exclude")
pats = [f"model.language_model.layers.{layer}*", f"model.layers.{layer}*"]
print(f"MTP layer {layer} (num_hidden_layers={text['num_hidden_layers']}, nextn={nextn}); patterns {pats}")

rc = 0
def fix(path, getter, setter):
    global rc
    if not os.path.exists(path):
        print(f"  {os.path.basename(path)}: absent, skipped"); return
    d = json.load(open(path))
    lst = getter(d)
    missing = [p for p in pats if p not in lst]
    if not missing:
        print(f"  {os.path.basename(path)}: already excluded ({len(lst)} patterns)"); return
    if a.check:
        print(f"  {os.path.basename(path)}: NOT excluded -- would add {missing}"); rc = 1; return
    if not os.path.exists(path + ".orig"):
        shutil.copy2(path, path + ".orig")
    setter(d, lst + missing)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f, indent=2); f.write("\n")
    os.replace(tmp, path)
    print(f"  {os.path.basename(path)}: added {missing} (backup {os.path.basename(path)}.orig)")

fix(cfg_path,
    lambda d: list(d["quantization_config"].get("ignore", [])),
    lambda d, l: d["quantization_config"].__setitem__("ignore", l))
fix(hfq_path,
    lambda d: list(d["quantization"].get("exclude_modules", [])),
    lambda d, l: d["quantization"].__setitem__("exclude_modules", l))
sys.exit(rc)
