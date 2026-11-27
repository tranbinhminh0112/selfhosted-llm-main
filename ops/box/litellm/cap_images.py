"""LiteLLM pre-call hook: keep the N newest images, marker the rest. Never 400.

THE PROBLEM THIS SOLVES IS ACCUMULATION, NOT PASTING.
`--limit-mm-per-prompt` caps images per PROMPT, and Claude Code re-sends the
entire conversation on every turn. So the cap applies to the whole session's
accumulated images, not to what the user just sent. Paste a fifth screenshot an
hour in and the request fails on a limit that reads as "per message":

    400 At most 4 image(s) may be provided in one prompt. (parameter=image)

Raising the engine limit postpones that; it does not remove it. A long session
will cross any fixed cap eventually, and when it does the user loses the turn.

So the proxy enforces the cap instead, and enforces it by TRIMMING rather than
refusing. The newest IMAGE_CAP images pass through untouched -- those are the
ones the current question is about -- and older ones become a text marker. The
request always succeeds, and the model can see that earlier images were dropped
rather than silently answering as though they never existed.

IMAGE_CAP MUST NOT EXCEED THE ENGINE'S --limit-mm-per-prompt, or the engine
rejects what the proxy let through and nothing is gained. Set from the
environment so the two can be re-aligned without editing code:
  2026-09-18: engine 4  -> IMAGE_CAP=4. Engine goes to 16 at the next boot;
              bump IMAGE_CAP to 16 then, in docker-compose.yml.

Replaces strip_images.py, which replaced EVERY image with a marker because the
engine was text-only (--language-model-only). Images are served now, so blanket
stripping would throw away input the model can actually read.

METRICS-ONLY POLICY: never log `data` -- it contains prompts, and an image
payload is prompt content. Counts only; never a media type, never any base64.
"""
import logging
import os

try:
    from litellm.integrations.custom_logger import CustomLogger
except ImportError:  # unit-tested without litellm
    class CustomLogger:  # type: ignore[no-redef]
        pass

_log = logging.getLogger("cap_images")
# Own handler: LiteLLM's container runs the root logger at WARNING with no
# handlers, so a plain .info() reaches nothing. See clamp_reasoning_effort.py.
if not _log.handlers:
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(asctime)s - %(name)s:%(levelname)s: %(message)s"))
    _log.addHandler(_handler)
    _log.setLevel(logging.INFO)
    _log.propagate = False


def _cap() -> int:
    try:
        return max(0, int(os.environ.get("IMAGE_CAP", "4")))
    except ValueError:
        return 4


MARKER = ("[older image omitted: this endpoint keeps only the most recent "
          "images in a conversation. Ask again with the image if you need it.]")

_IMAGE_TYPES = frozenset({"image", "image_url", "input_image"})
_trimmed = {}
_LOG_EVERY = 50


def _is_image(part) -> bool:
    return isinstance(part, dict) and str(part.get("type", "")) in _IMAGE_TYPES


def _walk(parts: list, out_positions: list, path: tuple) -> None:
    """Record the position of every image, oldest first, depth-first in order."""
    for i, part in enumerate(parts):
        if _is_image(part):
            out_positions.append(path + (i,))
        elif isinstance(part, dict) and isinstance(part.get("content"), list):
            _walk(part["content"], out_positions, path + (i, "content"))


def _replace_at(container, path: tuple, text_type: str) -> None:
    node = container
    for key in path[:-1]:
        node = node[key]
    # The marker must be spelled in the API the request is using: "text" on
    # chat/completions and /v1/messages, "input_text" on /v1/responses. vLLM
    # validates the body against the OpenAI TypedDicts, where the Responses
    # text part is Literal["input_text"], so a "text" marker there would turn
    # a trimmed request into a 422.
    node[path[-1]] = {"type": text_type, "text": MARKER}


class CapImages(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        if not isinstance(data, dict):
            return data
        # "messages" on chat/completions and /v1/messages; "input" on
        # /v1/responses, which carries the same content parts under a different
        # key and a different text-part spelling. Codex uses the responses
        # shape, so without this branch a Codex session accumulates images
        # until the ENGINE refuses the turn -- the exact failure this hook
        # exists to prevent, just on the path nobody had reached yet.
        if isinstance(data.get("messages"), list):
            items, text_type = data["messages"], "text"
        elif isinstance(data.get("input"), list):
            items, text_type = data["input"], "input_text"
        else:
            return data

        positions: list = []
        for mi, msg in enumerate(items):
            if isinstance(msg, dict) and isinstance(msg.get("content"), list):
                _walk(msg["content"], positions, (mi, "content"))

        cap = _cap()
        if len(positions) <= cap:
            return data

        # Oldest first in `positions`, so everything before the last `cap` goes.
        for path in positions[: len(positions) - cap]:
            _replace_at(items, path, text_type)

        n = len(positions) - cap
        seen = _trimmed[call_type] = _trimmed.get(call_type, 0) + n
        if seen == n or seen % _LOG_EVERY < n:
            _log.info("cap_images: %d image(s) in the prompt, cap %d -- "
                      "markered the %d oldest (call_type=%s) total=%d",
                      len(positions), cap, n, call_type, seen)
        return data


proxy_handler_instance = CapImages()
