"""Verify reasoning_effort handling end to end, from inside the LiteLLM container.

The runbook's check after touching clamp_reasoning_effort.py or the engine image.
Reads the master key from the container env and never prints it, so it can run
without the key ever reaching a shell history or a log.

    docker cp probe_effort.py llmstack_litellm:/tmp/
    docker exec llmstack_litellm python3 /tmp/probe_effort.py

Expected AFTER the clamp hook is loaded: every row 200 except the last, which must
still be 400 -- an unknown effort is left alone on purpose.
"""
import json, os, urllib.request, urllib.error

KEY = os.environ["LITELLM_MASTER_KEY"]
BASE = "http://127.0.0.1:4000"

def probe(label, path, body):
    req = urllib.request.Request(
        BASE + path, data=json.dumps(body).encode(),
        headers={"content-type": "application/json",
                 "Authorization": "Bearer " + KEY})
    try:
        r = urllib.request.urlopen(req, timeout=300)
        d = json.load(r)
        note = ""
        u = d.get("usage") or {}
        if u:
            note = "tokens=%s" % (u.get("output_tokens") or u.get("completion_tokens"))
        print(f"{label:<44} {r.status}  {note}")
    except urllib.error.HTTPError as e:
        msg = e.read().decode()[:200].replace("\n", " ")
        print(f"{label:<44} {e.code}  {msg}")

M = "deepseek-v41-flash"
msg = [{"role": "user", "content": "say pong"}]

probe("chat: effort=medium", "/v1/chat/completions",
      {"model": M, "messages": msg, "max_tokens": 32, "reasoning_effort": "medium"})
probe("chat: effort=minimal", "/v1/chat/completions",
      {"model": M, "messages": msg, "max_tokens": 32, "reasoning_effort": "minimal"})
probe("chat: effort=low", "/v1/chat/completions",
      {"model": M, "messages": msg, "max_tokens": 32, "reasoning_effort": "low"})
probe("messages: budget=4000 (think)", "/v1/messages",
      {"model": M, "messages": msg, "max_tokens": 4200,
       "thinking": {"type": "enabled", "budget_tokens": 4000}})
probe("messages: budget=10000 (think hard)", "/v1/messages",
      {"model": M, "messages": msg, "max_tokens": 10200,
       "thinking": {"type": "enabled", "budget_tokens": 10000}})
probe("messages: budget=1024", "/v1/messages",
      {"model": M, "messages": msg, "max_tokens": 1200,
       "thinking": {"type": "enabled", "budget_tokens": 1024}})
probe("messages: type=adaptive", "/v1/messages",
      {"model": M, "messages": msg, "max_tokens": 512,
       "thinking": {"type": "adaptive"}})
probe("messages: no thinking", "/v1/messages",
      {"model": M, "messages": msg, "max_tokens": 64})
probe("chat: chat_template_kwargs int 40", "/v1/chat/completions",
      {"model": M, "messages": msg, "max_tokens": 32,
       "chat_template_kwargs": {"reasoning_effort": 40}})
probe("chat: effort=xhigh", "/v1/chat/completions",
      {"model": M, "messages": msg, "max_tokens": 32, "reasoning_effort": "xhigh"})
# Must STILL be 400: unknown values are not guessed at.
probe("chat: effort=turbo (must stay 400)", "/v1/chat/completions",
      {"model": M, "messages": msg, "max_tokens": 32, "reasoning_effort": "turbo"})
