"""Exercise the patched _normalize_messages against the upstream copy.

Run INSIDE the vLLM container (it imports vllm):
    docker cp <dir> vllm_engine:/tmp/p && \
      docker exec vllm_engine python3 /tmp/p/test_responses_content_parts.py

Loads BOTH the .orig and the patched file and asserts on the difference, so a
green run means the patch changed exactly what it claims and nothing else:
Responses-API text parts render, everything the upstream file already handled
still renders identically, and unknown part types still raise.
"""
import importlib.util
import pathlib
import sys
from importlib.machinery import SourceFileLoader

HERE = pathlib.Path(__file__).resolve().parent


def load(name, path):
    # Loaded UNDER vllm.tokenizers, not as a top-level module: the file's first
    # imports are relative (`from .deepseek_v41_encoding import ...`), which
    # resolve against the package in the module's name and nothing else.
    # SourceFileLoader explicitly: the .orig extension has no registered loader,
    # so spec_from_file_location alone returns a spec with loader=None.
    full = f"vllm.tokenizers.{name}"
    spec = importlib.util.spec_from_file_location(full, path, loader=SourceFileLoader(full, str(path)))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[full] = mod
    spec.loader.exec_module(mod)
    return mod


orig = load("_dsv41_orig", HERE / "deepseek_v41_tokenizer.py.orig")
patched = load("_dsv41_patched", HERE / "deepseek_v41_tokenizer.py")

IMG = patched.IMAGE_PLACEHOLDER
failures = []


def check(label, cond):
    print(("  ok   " if cond else "  FAIL ") + label)
    if not cond:
        failures.append(label)


def raises(mod, messages):
    try:
        mod._normalize_messages(messages)
    except ValueError:
        return True
    return False


def msg(*parts, role="user"):
    return [{"role": role, "content": list(parts)}]


def text(t, part_type="text"):
    return {"type": part_type, "text": t}


print("the bug: what Codex actually sends")
# One user item with a Responses-API text part -- the exact shape of request
# 39bc68eb-157d-4d7d-a4c1-647de78abb8c.
codex = msg(text("hello", "input_text"))
check("upstream raises on input_text (this is the 400)", raises(orig, codex))
check("patched renders input_text",
      patched._normalize_messages(codex)[0]["content"] == "hello")

print("the other Responses spelling")
check("upstream raises on output_text", raises(orig, msg(text("hi", "output_text"))))
check("patched renders output_text",
      patched._normalize_messages(msg(text("hi", "output_text")))[0]["content"] == "hi")

print("mixed parts join with the V4.1 separator, in order")
mixed = msg(text("first", "input_text"), text("second", "text"), text("third", "output_text"))
check("three text parts join with '\\n\\n'",
      patched._normalize_messages(mixed)[0]["content"] == "first\n\nsecond\n\nthird")

print("images still work, and still work ALONGSIDE Responses text")
for kind in ("image_url", "input_image", "image_pil"):
    both = msg(text("look", "input_text"), {"type": kind})
    check(f"input_text + {kind} -> text then placeholder",
          patched._normalize_messages(both)[0]["content"] == f"look\n\n{IMG}")

print("nothing else changed: the upstream cases render identically")
same = [
    msg(text("plain")),
    msg(text("a"), text("b")),
    msg(text("t"), {"type": "image_url"}),
    [{"role": "assistant", "content": "already a string"}],
    [{"role": "system", "content": [{"type": "text", "text": "sys"}]}],
    [{"role": "tool", "content": [{"type": "text", "text": "out"}]}],
]
for i, case in enumerate(same):
    check(f"case {i} identical to upstream",
          patched._normalize_messages(case) == orig._normalize_messages(case))

print("unknown part types STILL raise -- the patch widens, it does not silence")
for kind in ("input_file", "input_audio", "refusal", "thinking", "video_url", None):
    check(f"{kind!r} still raises", raises(patched, msg({"type": kind, "text": "x"})))

print("an invalid role still raises")
check("role='moderator' raises", raises(patched, msg(text("x", "input_text"), role="moderator")))

print("the caller's messages are not mutated")
caller = msg(text("keep me", "input_text"))
patched._normalize_messages(caller)
check("input list untouched (deep-copied)",
      caller[0]["content"] == [{"type": "input_text", "text": "keep me"}])

print()
if failures:
    print(f"{len(failures)} FAILED: " + "; ".join(failures))
    raise SystemExit(1)
print("all assertions passed")
