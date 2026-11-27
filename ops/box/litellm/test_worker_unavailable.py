"""Prove the classifier is narrow and the redaction is total.

    python3 ops/box/litellm/test_worker_unavailable.py     (no litellm needed)

The risk this guards against is not "the message is ugly". It is rewriting an
error that was precise -- a 400 from the model, a bad key, a rate limit -- into
"the worker is restarting", which would send someone to look at infrastructure
when the problem is in their request. Every case below that must NOT be rewritten
is there because rewriting it would cost someone real time.
"""
import sys

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from worker_unavailable import MESSAGE, is_worker_unavailable, redact  # noqa: E402

failures = []


def check(label, got, want):
    ok = got == want
    print(("  ok  " if ok else "  FAIL") + f"  {label}")
    if not ok:
        failures.append(f"{label}: got {got!r}, want {want!r}")


print("rewritten -- these all mean 'the engine is not there'")
# Verbatim from LiteLLM_SpendLogs during the 2026-09-22 reclaim.
for label, text in [
    ("instance gone (aiohttp)",
     "litellm.InternalServerError: InternalServerError: Hosted_vllmException - "
     "Cannot connect to host 172.31.0.246:8001 ssl:<ssl.SSLContext object at "
     "0x71cca49e4d70> [Connect call failed ('172.31.0.246', 8001)]"),
    ("router cooled the only deployment",
     "No deployments available for selected model, Try again in 10 seconds. "
     "Passed model=deepseek-v41-flash"),
    ("spot watcher drained it",
     'ServiceUnavailableError: Hosted_vllmException - {"error":{"message":"draining",'
     '"type":"service_unavailable"}}'),
    ("vLLM still loading behind worker nginx",
     "litellm.BadGatewayError: 502 Bad Gateway from upstream"),
    ("connection refused", "ClientConnectorError: Connection refused"),
]:
    check(label, is_worker_unavailable(text), True)

print("NOT rewritten -- precise errors must keep their own message")
for label, text in [
    ("model rejected the request",
     'litellm.BadRequestError: Hosted_vllmException - {"error":{"message":"DeepSeek '
     'V4.1 supports text and image content only; got \'input_text\'"}}'),
    ("reasoning_effort out of vocabulary",
     "DeepSeek V4.1 reasoning_effort must be low, high, xhigh, max"),
    ("image cap", "At most 16 image(s) may be provided in one prompt."),
    ("team not allowed the model",
     "team not allowed to access model. This team can only access models=[...]"),
    ("bad key", "Authentication Error: invalid api key"),
    ("rate limited", "RateLimitError: too many requests"),
    ("context length", "This model's maximum context length is 524288 tokens"),
    ("empty", ""),
]:
    check(label, is_worker_unavailable(text), False)

print("redaction -- nothing internal may reach a client")
check("private 172.x:port", redact("host 172.31.0.246:8001 failed"),
      "host [redacted] failed")
check("private 10.x", redact("upstream 10.0.25.86 down"), "upstream [redacted] down")
check("private 192.168", redact("via 192.168.1.5"), "via [redacted]")
check("object address", redact("<ssl.SSLContext object at 0x71cca49e4d70>"),
      "<ssl.SSLContext object at [redacted]>")
check("the real one, end to end",
      redact("Cannot connect to host 172.31.0.246:8001 ssl:<ssl.SSLContext object "
             "at 0x71cca49e4d70> [Connect call failed ('172.31.0.246', 8001)]"),
      "Cannot connect to host [redacted] ssl:<ssl.SSLContext object at [redacted]> "
      "[Connect call failed ('[redacted]', 8001)]")
check("public IP is NOT redacted (it is not a leak)",
      redact("api.anthropic.com 8.8.8.8"), "api.anthropic.com 8.8.8.8")

print("the message itself")
check("names the cause", "spot" in MESSAGE.lower(), True)
check("says it self-heals", "on its own" in MESSAGE, True)
check("gives a time", "15 minutes" in MESSAGE, True)
check("says not charged", "charged" in MESSAGE, True)
check("carries no IP", any(c.isdigit() and "." in MESSAGE for c in "") or
      not any(seg.count(".") == 3 for seg in MESSAGE.split()), True)

print("the transform mechanism -- the part that silently does nothing if wrong")
import asyncio  # noqa: E402
try:
    from fastapi import HTTPException  # noqa: E402
    from worker_unavailable import WorkerUnavailable, build_http_exception  # noqa: E402

    he = build_http_exception(Exception("Cannot connect to host 172.31.0.246:8001"))
    check("is a fastapi HTTPException (anything else is swallowed)",
          isinstance(he, HTTPException), True)
    check("503, not 500", he.status_code, 503)
    check("carries Retry-After", (he.headers or {}).get("Retry-After"), "60")
    check("message is the friendly one", he.detail["error"]["message"], MESSAGE)
    check("no private IP survived into the client payload",
          "172.31" in str(he.detail), False)

    hook = WorkerUnavailable()
    got = asyncio.run(hook.async_post_call_failure_hook(
        request_data={"model": "deepseek-v41-flash"},
        original_exception=Exception("Cannot connect to host 172.31.0.246:8001"),
        user_api_key_dict=None))
    check("hook RETURNS it (does not raise)", isinstance(got, HTTPException), True)

    got2 = asyncio.run(hook.async_post_call_failure_hook(
        request_data={"model": "deepseek-v41-flash"},
        original_exception=Exception("At most 16 image(s) may be provided"),
        user_api_key_dict=None))
    check("a precise error is left alone", got2, None)
except ImportError:
    print("  skip  fastapi not installed locally -- run inside the container")

print()
if failures:
    print(f"{len(failures)} FAILED")
    for f in failures:
        print("  -", f)
    raise SystemExit(1)
print("all assertions passed")
