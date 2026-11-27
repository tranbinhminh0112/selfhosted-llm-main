#!/usr/bin/env python3
"""Teach the DeepSeek V4.1 tokenizer the Responses API's text part types.

Run:  ./patch_responses_content_parts.py     (writes the patched file next to
      the .orig, and refuses to run if the .orig has drifted)

WHAT IT FIXES
-------------
2026-09-21 08:34:12 UTC, request 39bc68eb-157d-4d7d-a4c1-647de78abb8c, from a
Codex CLI user:

    400 DeepSeek V4.1 supports text and image content only; got 'input_text'

`input_text` is how the OpenAI **Responses API** spells a text content part --
`text` is the Chat Completions spelling. Codex 0.153.0 talks to /v1/responses
only (`wire_api = "chat"` was removed upstream), so EVERY Codex turn carries
`input_text` parts and every Codex turn against this model fails before any
inference happens.

THE BUG: vLLM's Responses endpoint hands user message items to the renderer
UNCHANGED. `responses/utils.py::_construct_message_from_response_item` flattens
assistant, tool-call and tool-output items into chat messages, but ends with a
bare `return item` for everything else -- so a user item keeps its original
`{"type": "input_text", ...}` parts. Those reach this tokenizer's
`_normalize_messages`, whose accepted set is narrower than vLLM's own generic
parser:

    deepseek_v41.py     text, image_url, input_image, image_pil
    chat_utils.py       text, input_text, output_text, refusal, thinking,
      (MM_PARSER_MAP)   image_url, input_image, image_pil, audio, video, ...

The generic parser has handled `input_text` since the Responses API landed; the
model-specific tokenizer was written against the Chat Completions vocabulary
and never updated. This patch closes exactly that gap.

WHY THE PROXY CANNOT FIX IT
---------------------------
The obvious cheaper fix -- rewrite `input_text` -> `text` in a LiteLLM pre-call
hook, the way clamp_reasoning_effort.py rewrites effort names -- does not work.
vLLM validates `ResponsesRequest.input` against the OpenAI TypedDicts, where
`ResponseInputTextParam.type` is `Literal["input_text"]`. Measured against the
live engine:

    part type "input_text"  ->  400 "supports text and image content only"
    part type "text"        ->  400 "240 validation errors ... Input should be
                                    'input_text'"

So the proxy can only choose which 400 the user gets. (Flattening a text-only
part list into a plain string DOES pass both layers -- verified -- but it
silently drops any image in a mixed list, so it is a workaround, not this fix.)

SCOPE: `input_text` and `output_text` only -- the Responses API's two text
spellings. `refusal` and `thinking` are left to raise, deliberately: `thinking`
is reasoning content and concatenating it into `content` would corrupt the
prompt format rather than fail loudly. Unknown part types keep 400ing, for the
same reason clamp_reasoning_effort.py lets unknown effort names through to a
400: silent rewriting is how GLM's `max` default hid for a week.
"""
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
ORIG = HERE / "deepseek_v41_tokenizer.py.orig"
OUT = HERE / "deepseek_v41_tokenizer.py"

# Matched verbatim against the pinned image. If this no longer matches, the file
# changed and the patch MUST be re-reviewed rather than force-applied.
TARGET = '''                part_type = block.get("type")
                if part_type == "text":
                    parts.append(block.get("text", ""))
'''

REPLACEMENT = '''                part_type = block.get("type")
                # PATCHED (see patch_responses_content_parts.py). "input_text"
                # and "output_text" are the Responses API's spellings of a text
                # part; vLLM's own MM_PARSER_MAP in chat_utils.py maps all three
                # to the same thing. Upstream accepted only "text" here, so
                # every /v1/responses request -- i.e. every Codex turn -- 400ed
                # before inference.
                if part_type in ("text", "input_text", "output_text"):
                    parts.append(block.get("text", ""))
'''


def main() -> int:
    src = ORIG.read_text()
    if src.count(TARGET) != 1:
        print(f"REFUSING: the text-part branch matched {src.count(TARGET)} times, not 1.\n"
              "The image's copy of this file changed -- re-review the patch.", file=sys.stderr)
        return 1
    out = src.replace(TARGET, REPLACEMENT)
    OUT.write_text(out)
    print(f"wrote {OUT} ({len(out.splitlines())} lines, was {len(src.splitlines())})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
