"""LiteLLM pre-call hook: keep reasoning_effort inside the set DeepSeek-V4.1 accepts.

DeepSeek-V4.1-Flash renders the effort into the prompt as a numeric budget line
("Reasoning Effort: 50 (range 1-100, ...)"). vLLM's encoder maps names to that
scale, and REJECTS anything else -- vllm/tokenizers/deepseek_v41.py:

    REASONING_EFFORT_MAPPINGS = {"low": 25, "high": 50, "xhigh": 75, "max": 100}
    ...
    raise ValueError("DeepSeek V4.1 reasoning_effort must be low, high, xhigh,
                      max, or an integer within [1, 100] in chat_template_kwargs")

The OpenAI vocabulary is wider than that. LiteLLM's proxy accepts
none/minimal/low/medium/high/xhigh/max, so `minimal` and `medium` reach vLLM and
400 the whole request before any inference. Observed in production at
2026-09-16 10:15:57 and 10:15:58 UTC: two 400s on /v1/chat/completions, one team key. Codex CLI defaults
model_reasoning_effort="medium", and Cursor sends medium too, so this is a
default-configuration failure, not an exotic one.

This is the opposite of the GLM-5.3 trap, where an unrecognised effort silently
became `max` -- the most expensive setting -- and nobody noticed. Here it is a
hard failure, which is better, but it is still a failure the caller cannot fix
without knowing our model's private vocabulary. So we translate at the proxy:
every client keeps its own defaults and the request goes through.

THREE SHAPES carry this value, and all three are handled:

    chat/completions   reasoning_effort: "medium"
    chat_template_kwargs   {"reasoning_effort": 50}   the only int 1-100 route
    responses          reasoning: {"effort": "medium", "summary": "auto"}

The third was missed until 2026-09-21 and is the one Codex sends -- see the
Codex entry in FINDINGS.md. It did not show up sooner only because a second bug
(the tokenizer rejecting `input_text`) failed those requests first.

TRANSLATION, nearest valid level, ties broken UPWARD:

    minimal -> low     (25)   there is no level below `low`
    medium  -> high    (50)   which is also the server default, so `medium`
                              behaves exactly like sending nothing at all

Upward, because a caller asking for `medium` asked for more than `low`, and
because landing on the default is the least surprising outcome we can give them.
The band is narrow -- one step -- so the cost of being wrong is small either way.

NOT translated: none/low/high/xhigh/max (already valid), and any string outside
the OpenAI vocabulary. An unknown value still 400s on purpose: silently
rewriting junk is how GLM's `max` default went unnoticed for a week.

The `thinking` clause is insurance, not a live fix. /v1/messages passes
`thinking` through to vLLM's native Anthropic endpoint, where it never becomes a
reasoning_effort at all (verified: budget_tokens 1024/4000/10000 and
type=adaptive all return 200). But on the CHAT path LiteLLM's hosted_vllm
transformer converts it, through the same bucketing that produces `medium`:

    llms/hosted_vllm/chat/transformation.py
      thinking = non_default_params.pop("thinking", None)
      if thinking.get("type") == "enabled":
          if "reasoning_effort" not in non_default_params:      # <-- our lever
              non_default_params["reasoning_effort"] = \
                  reasoning_effort_from_thinking_budget(thinking["budget_tokens"])

Setting reasoning_effort ourselves takes that branch away. We only do it for
non-Anthropic call types: adding the key to an Anthropic-shaped body would put
an unknown field on a request path that works today. `disabled` and `adaptive`
are deliberately left alone -- the hosted_vllm transformer ignores both, so they
cannot produce an invalid value, and changing them here would change behaviour
beyond the bug.

METRICS-ONLY POLICY: this hook must never log `data` -- it contains prompts. It
logs one counter-style line naming the effort levels only.

LOGGING: the hook installs its own stderr handler. LiteLLM's container runs the
root logger at WARNING with NO handlers, so a plain
`logging.getLogger(__name__).info(...)` is discarded -- which is why
strip_server_tools.py had not emitted a single line in its entire life on the box
(checked 2026-09-17: zero matches across the full container history). Without a
handler of our own there would be no way to answer "is anyone still sending
medium?". Repeats are counted rather than printed: a misconfigured client sends
the same value on every request, and one line per request would bury everything
else in the log.
"""
import logging
from typing import Any

try:
    from litellm.integrations.custom_logger import CustomLogger
except ImportError:  # the mapping is unit-tested on a laptop, without litellm
    class CustomLogger:  # type: ignore[no-redef]
        pass

_log = logging.getLogger("clamp_reasoning_effort")
if not _log.handlers:  # see LOGGING in the module docstring
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(asctime)s - %(name)s:%(levelname)s: %(message)s"))
    _log.addHandler(_handler)
    _log.setLevel(logging.INFO)
    _log.propagate = False

# (value seen, value sent on, call type) -> how many times. Logged on the first
# occurrence and every _LOG_EVERY after it, so a steadily misconfigured client
# stays visible as a count without writing a line per request.
_rewrites: dict = {}
_LOG_EVERY = 100


def _note(before, after, call_type) -> None:
    key = (repr(before), repr(after), str(call_type))
    seen = _rewrites[key] = _rewrites.get(key, 0) + 1
    if seen == 1 or seen % _LOG_EVERY == 0:
        _log.info("clamp_reasoning_effort: %s -> %s (call_type=%s) x%d",
                  key[0], key[1], key[2], seen)

# Names vLLM's deepseek_v41 encoder accepts. "none" is handled before the
# mapping table (it switches thinking off), so it is valid without being a level.
VALID_NAMES = frozenset({"none", "low", "high", "xhigh", "max"})

# OpenAI levels DeepSeek has no equivalent for -> nearest level it does have.
NEAREST_VALID = {"minimal": "low", "medium": "high"}

# Anthropic thinking budget -> a level DeepSeek accepts. The floors are
# LiteLLM's own DEFAULT_REASONING_EFFORT_*_THINKING_BUDGET constants (16384 max,
# 8192 xhigh, 4096 high, 2048 medium, 1024 low) with the medium band folded into
# `high`, which is what NEAREST_VALID does for the explicit label.
_BUDGET_LADDER = ((16384, "max"), (8192, "xhigh"), (2048, "high"))

# /v1/messages: `thinking` reaches vLLM untranslated and must stay untouched.
ANTHROPIC_CALL_TYPES = frozenset({"anthropic_messages", "aanthropic_messages"})


def normalize_effort(effort: Any) -> Any:
    """The value DeepSeek will accept, or None when there is nothing to change.

    None means "leave it exactly as it is" -- both for values that are already
    valid and for values we refuse to guess at.
    """
    if isinstance(effort, bool):
        return None                      # bool is an int subclass; not an effort
    if isinstance(effort, int):
        clamped = min(100, max(1, effort))
        return clamped if clamped != effort else None
    if isinstance(effort, str):
        return NEAREST_VALID.get(effort)  # None for valid AND for unknown
    return None


def effort_from_thinking_budget(budget: int) -> str:
    for floor, name in _BUDGET_LADDER:
        if budget >= floor:
            return name
    return "low"


class ClampReasoningEffort(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        if not isinstance(data, dict):
            return data

        # Top-level (OpenAI `reasoning_effort`) and the chat_template_kwargs form,
        # which is the only way to reach the integer 1-100 scale: vLLM's top-level
        # field is a Literal and 422s on an int before the encoder ever sees it.
        for container in (data, data.get("chat_template_kwargs")):
            if not isinstance(container, dict) or "reasoning_effort" not in container:
                continue
            before = container["reasoning_effort"]
            after = normalize_effort(before)
            if after is not None:
                container["reasoning_effort"] = after
                _note(before, after, call_type)

        # /v1/responses spells it NESTED and with a different key:
        #   reasoning: {"effort": "medium", "summary": "auto"}
        # Codex 0.153.0 talks to that endpoint only and defaults to "medium",
        # so this -- not the top-level field -- is the shape Codex actually
        # sends. Measured against the engine on 2026-09-21: reasoning.effort
        # medium and minimal both reach the tokenizer and 400 exactly like the
        # chat-path values do, while "high" returns 200. vLLM maps
        # request.reasoning.effort into the tokenizer's chat_template_kwargs,
        # so the two paths fail identically and must be fixed identically.
        reasoning = data.get("reasoning")
        if isinstance(reasoning, dict) and "effort" in reasoning:
            before = reasoning["effort"]
            after = normalize_effort(before)
            if after is not None:
                reasoning["effort"] = after
                _note(before, after, call_type)

        thinking = data.get("thinking")
        if (
            call_type not in ANTHROPIC_CALL_TYPES
            and isinstance(thinking, dict)
            and thinking.get("type") == "enabled"
            and "reasoning_effort" not in data
        ):
            budget = thinking.get("budget_tokens")
            if isinstance(budget, int) and not isinstance(budget, bool):
                data["reasoning_effort"] = effort_from_thinking_budget(budget)
                _note("thinking budget", data["reasoning_effort"], call_type)

        return data


proxy_handler_instance = ClampReasoningEffort()
