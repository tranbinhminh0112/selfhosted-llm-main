"""LiteLLM hook: say "the worker is restarting" instead of leaking a stack trace.

WHAT THE TEAM SEES TODAY when the spot worker is reclaimed, verified from
LiteLLM_SpendLogs during the 2026-09-22 interruption:

    500  litellm.InternalServerError: InternalServerError: Hosted_vllmException -
         Cannot connect to host 172.31.0.246:8001 ssl:<ssl.SSLContext object at
         0x71cca49e4d70> [Connect call failed ('172.31.0.246', 8001)]

Two problems, in order of importance:

1. IT IS NOT ACTIONABLE. Nothing in that string tells an engineer whether to
   retry in thirty seconds, go get coffee, or report a bug. The honest answer --
   "a spot instance was reclaimed, it comes back by itself, typically within
   fifteen minutes" -- is knowable at the proxy and simply is not being said.

2. IT LEAKS INTERNAL TOPOLOGY. The worker's private IP, the port, and the TLS
   context address go to every client on every failure. That is the opposite of
   the posture the rest of this stack holds: the team gets a port-forward, not a
   view of the estate.

The sibling message, "No deployments available for selected model, Try again in
10 seconds", is already reasonable -- it is only reworded here so the two failure
modes read as one situation instead of two unrelated bugs.

WHAT THIS DOES NOT DO: it does not retry, mask, or swallow. The request still
fails and still records a failure in the spend table with its original error in
`metadata.error_information`, which is where incident reconstruction reads from.
Only the client-facing message changes.

METRICS-ONLY POLICY: never log `data` -- it holds prompts. Counts only.

HOW THE TRANSFORM ACTUALLY HAPPENS -- read the call site, do not trust the
docstring. litellm/proxy/utils.py:2581 does this:

    hook_result = await _callback.async_post_call_failure_hook(...)
    if isinstance(hook_result, HTTPException) ...:  transformed_exception = hook_result
    except HTTPException as e:                      transformed_exception = e
    except Exception as e:
        verbose_proxy_logger.exception("[Non-Blocking] Error in ...")   # SWALLOWED

So ONLY a fastapi HTTPException -- returned or raised -- reaches the client.
Raising litellm's own ServiceUnavailableError, which is the obvious thing to
write and what the first draft of this file did, is caught by that last clause
and logged as non-blocking. The hook would have appeared installed, emitted no
error, and changed nothing. That is precisely the failure this stack has hit
before: strip_server_tools.py ran for weeks without emitting a line because the
root logger had no handlers. A hook that silently does nothing looks exactly
like a hook that works, until the day you need it.
"""
import logging
import re
from typing import Any

try:
    from litellm.integrations.custom_logger import CustomLogger
except ImportError:  # unit-tested on a laptop, without litellm
    class CustomLogger:  # type: ignore[no-redef]
        pass

_log = logging.getLogger("worker_unavailable")
# Own handler: LiteLLM's container runs the root logger at WARNING with no
# handlers, so a plain .info() reaches nothing. See clamp_reasoning_effort.py.
if not _log.handlers:
    _h = logging.StreamHandler()
    _h.setFormatter(logging.Formatter("%(asctime)s - %(name)s:%(levelname)s: %(message)s"))
    _log.addHandler(_h)
    _log.setLevel(logging.INFO)
    _log.propagate = False

# Signatures of "the engine is not there", each seen in production on 09-22.
_UNAVAILABLE = (
    "cannot connect to host",          # instance gone; aiohttp connect failure
    "no deployments available",        # router cooled the only deployment
    "connect call failed",
    "connection refused",
    "server disconnected",
    "bad gateway",                     # worker nginx up, vLLM still loading
    '"message":"draining"',            # spot watcher saw the 2-minute notice
)

MESSAGE = (
    "The self-hosted model is temporarily unavailable: its GPU worker is a spot "
    "instance and is restarting. It comes back on its own, usually within 15 "
    "minutes, and no action is needed from you. Retry in a minute, or use a "
    "hosted model if the work cannot wait. Nothing was charged for this request."
)

# Strip anything that would put internal topology in a client-visible string:
# private IPs, host:port pairs, and the object addresses aiohttp embeds.
_REDACT = re.compile(
    r"(\b(?:10|172|192)\.\d{1,3}\.\d{1,3}\.\d{1,3}(?::\d+)?\b)"
    r"|(0x[0-9a-fA-F]{6,})"
)

_seen: dict = {}
_LOG_EVERY = 50


def _note(kind: str) -> None:
    n = _seen[kind] = _seen.get(kind, 0) + 1
    if n == 1 or n % _LOG_EVERY == 0:
        _log.info("worker_unavailable: rewrote a %s failure x%d", kind, n)


def is_worker_unavailable(exc: Any) -> bool:
    """True when this failure means 'the engine is not there right now'.

    Deliberately narrow. A 400 from the model, a rate limit, or a bad key are
    the caller's problem and must keep their own messages -- rewriting those
    would turn a precise error into a misleading one, which is worse than an
    ugly error.
    """
    text = str(exc).lower()
    return any(sig in text for sig in _UNAVAILABLE)


def redact(text: str) -> str:
    """Remove private IPs and object addresses from a client-visible string."""
    return _REDACT.sub("[redacted]", text)


def build_http_exception(exc: Any):
    """The 503 the client should see. RETURNED, never raised as a litellm error.

    503 rather than 500: this is genuinely "try again shortly", and it is what a
    client's own retry logic is built to back off on. Retry-After makes that
    explicit instead of leaving every client to guess.
    """
    from fastapi import HTTPException

    return HTTPException(
        status_code=503,
        detail={"error": {"message": MESSAGE,
                          "type": "service_unavailable",
                          "code": "worker_restarting"}},
        headers={"Retry-After": "60"},
    )
    # WHAT THE CLIENT ACTUALLY RECEIVES, captured live during the 2026-09-23
    # restart. LiteLLM re-wraps `detail` in its own envelope rather than passing
    # it through, so the shape is:
    #   error.message  <- ours, intact
    #   error.code     <- "503"
    #   error.type     <- "None"   (LiteLLM stringifying its own null attribute,
    #                               not something this hook can set)
    #   error.provider_specific_fields.error  <- our dict verbatim, with
    #                               type=service_unavailable, code=worker_restarting
    # No functional impact: clients branch on the 503 status and show the
    # message. Recorded so the stray "None" is a known quirk of LiteLLM's error
    # serialisation and not a bug someone re-investigates later.


class WorkerUnavailable(CustomLogger):
    async def async_post_call_failure_hook(
        self,
        request_data: dict | None = None,
        original_exception: Exception | None = None,
        user_api_key_dict: Any = None,
        **kwargs: Any,
    ):
        # Signature has gained parameters across LiteLLM releases; accept
        # whatever arrives rather than breaking on an upgrade.
        exc = original_exception or kwargs.get("original_exception")
        if exc is None or not is_worker_unavailable(exc):
            return
        _note(type(exc).__name__)
        return build_http_exception(exc)


proxy_handler_instance = WorkerUnavailable()
