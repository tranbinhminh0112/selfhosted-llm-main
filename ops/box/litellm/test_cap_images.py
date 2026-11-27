"""Prove the cap keeps the NEWEST images and never refuses.

    python3 ops/box/litellm/test_cap_images.py     (no litellm needed)
"""
import asyncio
import copy
import os
import sys

sys.path.insert(0, __file__.rsplit("/", 1)[0])
os.environ["IMAGE_CAP"] = "4"
import cap_images as mod  # noqa: E402
from cap_images import CapImages, MARKER  # noqa: E402

HOOK = CapImages()


def call(data, call_type="anthropic_messages"):
    return asyncio.run(HOOK.async_pre_call_hook(None, None, data, call_type))


def check(label, got, want):
    assert got == want, f"{label}: got {got!r}, want {want!r}"
    print(f"  ok  {label}")


def img(tag):
    return {"type": "image", "source": {"type": "base64", "data": tag}}


def tags(d):
    """Which images survived, in order; markers show as None.

    Reads whichever container the request uses -- "messages" on the chat and
    Anthropic paths, "input" on /v1/responses -- so the same assertions apply
    to both shapes.
    """
    out = []
    for m in d.get("messages") or d.get("input") or []:
        c = m.get("content")
        if not isinstance(c, list):
            continue
        for p in c:
            if p.get("type") == "image":
                out.append(p["source"]["data"])
            elif p.get("type") in ("text", "input_text") and p.get("text") == MARKER:
                out.append(None)
            elif isinstance(p.get("content"), list):
                for q in p["content"]:
                    if q.get("type") == "image":
                        out.append(q["source"]["data"])
                    elif q.get("type") == "text" and q.get("text") == MARKER:
                        out.append(None)
    return out


print("under the cap -- untouched")
d = {"messages": [{"role": "user", "content": [img("a"), img("b")]}]}
before = copy.deepcopy(d)
check("2 images with cap 4", call(d), before)

print("exactly at the cap -- untouched")
d = {"messages": [{"role": "user", "content": [img(x) for x in "abcd"]}]}
before = copy.deepcopy(d)
check("4 images with cap 4", call(d), before)

print("over the cap -- the NEWEST survive")
d = {"messages": [{"role": "user", "content": [img(x) for x in "abcdef"]}]}
check("6 images -> 2 oldest markered", tags(call(d)), [None, None, "c", "d", "e", "f"])

print("accumulated across a conversation, which is the real case")
d = {"messages": [
    {"role": "user", "content": [{"type": "text", "text": "first"}, img("t1")]},
    {"role": "assistant", "content": [{"type": "text", "text": "ok"}]},
    {"role": "user", "content": [img("t2"), img("t3")]},
    {"role": "user", "content": [img("t4"), img("t5")]},
]}
out = call(d)
check("oldest across messages dropped", tags(out), [None, "t2", "t3", "t4", "t5"])
check("text content preserved", out["messages"][0]["content"][0]["text"], "first")
check("assistant turn untouched", out["messages"][1]["content"][0]["text"], "ok")

print("images nested in tool_result count too")
d = {"messages": [
    {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1",
                                  "content": [img("r1"), img("r2")]}]},
    {"role": "user", "content": [img(x) for x in "abc"]},
]}
out = call(d)
check("nested counted and trimmed oldest-first", tags(out), [None, "r2", "a", "b", "c"])
check("tool_use_id preserved", out["messages"][0]["content"][0]["tool_use_id"], "t1")

print("the Responses shape -- data['input'], and an input_text marker")
d = {"input": [{"type": "message", "role": "user",
                "content": [img(x) for x in "abcdef"]}]}
out = call(d)
check("keeps the newest 4", tags(out), [None, None, "c", "d", "e", "f"])
check("marker is spelled input_text, not text",
      {part["type"] for part in out["input"][0]["content"] if part.get("text") == MARKER},
      {"input_text"})
check("surrounding item keys survive", out["input"][0]["role"], "user")

d = {"input": [{"type": "message", "role": "user", "content": [img("a")]},
               {"type": "message", "role": "user",
                "content": [{"type": "input_text", "text": "q"}, img("b")]}]}
check("under the cap, nothing is touched", tags(call(d)), ["a", "b"])
check("input as a plain string is ignored", call({"input": "hi"}), {"input": "hi"})
check("messages wins when both are present",
      "input_text" not in str(call({"messages": [{"role": "user", "content": [img(x) for x in "abcdef"]}],
                                    "input": [{"type": "message", "content": [img("z")]}]})),
      True)

print("things it must not touch")
plain = {"messages": [{"role": "user", "content": "hello"}]}
check("string content", call(copy.deepcopy(plain)), plain)
check("no messages key", call({"model": "x"}), {"model": "x"})
check("non-dict data", call(None), None)

print("cap is configurable, and 0 markers everything")
os.environ["IMAGE_CAP"] = "16"
d = {"messages": [{"role": "user", "content": [img(str(i)) for i in range(10)]}]}
check("10 images under a cap of 16", tags(call(d)), [str(i) for i in range(10)])
os.environ["IMAGE_CAP"] = "0"
check("cap 0 markers all", tags(call({"messages": [{"role": "user", "content": [img("z")]}]})), [None])
os.environ["IMAGE_CAP"] = "4"

print("\nall assertions passed")
