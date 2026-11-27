"""Prove the effort translation table before it goes in front of the team.

Runs without litellm installed (the hook falls back to a stub base class), so it
can be run on a laptop:  python3 ops/box/litellm/test_clamp_reasoning_effort.py
"""
import asyncio
import sys

sys.path.insert(0, __file__.rsplit("/", 1)[0])
import clamp_reasoning_effort as mod  # noqa: E402
from clamp_reasoning_effort import (  # noqa: E402
    ClampReasoningEffort,
    effort_from_thinking_budget,
    normalize_effort,
)

HOOK = ClampReasoningEffort()


def call(data, call_type="acompletion"):
    return asyncio.run(HOOK.async_pre_call_hook(None, None, data, call_type))


def check(label, got, want):
    assert got == want, f"{label}: got {got!r}, want {want!r}"
    print(f"  ok  {label}")


print("normalize_effort -- None means 'leave it alone'")
check("medium -> high", normalize_effort("medium"), "high")
check("minimal -> low", normalize_effort("minimal"), "low")
for valid in ("none", "low", "high", "xhigh", "max"):
    check(f"{valid} untouched", normalize_effort(valid), None)
check("unknown string untouched (400s on purpose)", normalize_effort("turbo"), None)
check("int in range untouched", normalize_effort(25), None)
check("int 0 clamped up", normalize_effort(0), 1)
check("int 500 clamped down", normalize_effort(500), 100)
check("True is not an effort", normalize_effort(True), None)
check("None untouched", normalize_effort(None), None)

print("effort_from_thinking_budget -- LiteLLM floors, medium band folded up")
check("31999 (ultrathink)", effort_from_thinking_budget(31999), "max")
check("16384", effort_from_thinking_budget(16384), "max")
check("10000 (think hard)", effort_from_thinking_budget(10000), "xhigh")
check("4096", effort_from_thinking_budget(4096), "high")
check("4000 (think) -- was medium, the 400", effort_from_thinking_budget(4000), "high")
check("2048", effort_from_thinking_budget(2048), "high")
check("1024", effort_from_thinking_budget(1024), "low")
check("0", effort_from_thinking_budget(0), "low")

print("hook -- the request the team actually sent")
check("chat medium", call({"reasoning_effort": "medium"})["reasoning_effort"], "high")
check("chat minimal", call({"reasoning_effort": "minimal"})["reasoning_effort"], "low")
check("chat low kept", call({"reasoning_effort": "low"})["reasoning_effort"], "low")
check("chat none kept", call({"reasoning_effort": "none"})["reasoning_effort"], "none")
check("chat_template_kwargs int kept",
      call({"chat_template_kwargs": {"reasoning_effort": 40}})["chat_template_kwargs"]["reasoning_effort"], 40)
check("chat_template_kwargs medium",
      call({"chat_template_kwargs": {"reasoning_effort": "medium"}})["chat_template_kwargs"]["reasoning_effort"], "high")
check("no effort key -> untouched", call({"messages": []}), {"messages": []})

print("hook -- the Responses shape, which is what Codex sends")
check("reasoning.effort medium -> high",
      call({"reasoning": {"effort": "medium", "summary": "auto"}}, "aresponses")["reasoning"]["effort"], "high")
check("reasoning.effort minimal -> low",
      call({"reasoning": {"effort": "minimal"}}, "aresponses")["reasoning"]["effort"], "low")
check("summary is left alone",
      call({"reasoning": {"effort": "medium", "summary": "auto"}}, "aresponses")["reasoning"]["summary"], "auto")
check("reasoning.effort high untouched",
      call({"reasoning": {"effort": "high"}}, "aresponses")["reasoning"]["effort"], "high")
check("unknown reasoning.effort still passes through to its 400",
      call({"reasoning": {"effort": "turbo"}}, "aresponses")["reasoning"]["effort"], "turbo")
check("reasoning without an effort key survives",
      call({"reasoning": {"summary": "auto"}}, "aresponses"), {"reasoning": {"summary": "auto"}})
check("reasoning: null is not a dict and is ignored",
      call({"reasoning": None}, "aresponses"), {"reasoning": None})
check("both shapes at once are both fixed",
      [call({"reasoning_effort": "medium", "reasoning": {"effort": "minimal"}},
            "aresponses")[k] for k in ("reasoning_effort", "reasoning")],
      ["high", {"effort": "low"}])

print("hook -- thinking, only off the Anthropic path")
check("chat thinking 4000 -> explicit high",
      call({"thinking": {"type": "enabled", "budget_tokens": 4000}})["reasoning_effort"], "high")
check("anthropic_messages left alone",
      "reasoning_effort" in call({"thinking": {"type": "enabled", "budget_tokens": 4000}},
                                 "anthropic_messages"), False)
check("explicit effort wins over thinking",
      call({"reasoning_effort": "max", "thinking": {"type": "enabled", "budget_tokens": 1024}})["reasoning_effort"], "max")
check("thinking disabled left alone",
      "reasoning_effort" in call({"thinking": {"type": "disabled"}}), False)
check("thinking adaptive left alone",
      "reasoning_effort" in call({"thinking": {"type": "adaptive"}}), False)
check("non-dict data survives", call(None), None)

print("logging -- repeats are counted, not printed")
mod._rewrites.clear()
for _ in range(3):
    call({"reasoning_effort": "medium"})
check("3 identical rewrites -> one counter entry", len(mod._rewrites), 1)
check("counted all 3", list(mod._rewrites.values()), [3])
call({"reasoning_effort": "minimal"})
check("a different value is its own entry", len(mod._rewrites), 2)
check("handler installed, not relying on the root logger",
      bool(mod._log.handlers) and mod._log.propagate is False, True)

print("\nall assertions passed")
