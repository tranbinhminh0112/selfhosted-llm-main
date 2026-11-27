"""LiteLLM pre-call hook: drop Anthropic SERVER-side tools before the request reaches vLLM.

Claude Code (interactive sessions, 2.1.26x) adds Anthropic's hosted tools to the
`tools` array when WebSearch/WebFetch are permitted:

    {"type": "web_search_20250305", "name": "web_search", "max_uses": 8}

Those run on Anthropic's servers; vLLM's /v1/messages only knows client tools and
requires `input_schema` on every entry, so the whole request is rejected with
    400 ... ('body', 'tools', 0, 'input_schema') Field required
before any inference (first seen 2026-09-11 07:36 UTC). The model never saw
those tools on the box anyway, so removing them changes nothing the model could
do; it turns a hard failure into a normal turn.

Kept: any tool with `input_schema` (Anthropic client tool) or `function`
(OpenAI-style). Dropped: entries whose `type` starts with a hosted-tool prefix,
plus the tool_choice if it named a dropped tool.

METRICS-ONLY POLICY: this hook must never log `data` -- it contains prompts.
It records only a counter-style line with the dropped tool TYPES.
"""
import logging

from litellm.integrations.custom_logger import CustomLogger

_log = logging.getLogger("strip_server_tools")
# LiteLLM's container runs the root logger at WARNING with no handlers, so the
# line below was discarded for this hook's entire life on the box (zero matches
# across the full container history, checked 2026-09-17). Install a handler so
# "did the hook fire?" is answerable from `docker logs`.
if not _log.handlers:
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(asctime)s - %(name)s:%(levelname)s: %(message)s"))
    _log.addHandler(_handler)
    _log.setLevel(logging.INFO)
    _log.propagate = False

_HOSTED_PREFIXES = ("web_search", "web_fetch", "computer_", "bash_", "text_editor_",
                    "code_execution", "str_replace_")


def _is_client_tool(t) -> bool:
    if not isinstance(t, dict):
        return True
    if "input_schema" in t or "function" in t:
        return True
    ty = str(t.get("type", ""))
    return not ty.startswith(_HOSTED_PREFIXES)


class StripServerTools(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        tools = data.get("tools") if isinstance(data, dict) else None
        if not isinstance(tools, list) or not tools:
            return data
        kept = [t for t in tools if _is_client_tool(t)]
        if len(kept) == len(tools):
            return data
        dropped = [str(t.get("type", "?")) for t in tools if not _is_client_tool(t)]
        _log.info("strip_server_tools: dropped %d hosted tool(s) %s (call_type=%s)",
                  len(dropped), dropped, call_type)
        if kept:
            data["tools"] = kept
        else:
            data.pop("tools", None)
            data.pop("tool_choice", None)
        tc = data.get("tool_choice")
        if isinstance(tc, dict) and tc.get("name") and tc["name"] not in {t.get("name") for t in kept}:
            data.pop("tool_choice", None)
        return data


proxy_handler_instance = StripServerTools()
