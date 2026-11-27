"""Send the exact shapes that were 400ing, through the proxy, from inside it.
Before the hook: both return 400 "At most 0 image(s)". After: both 200."""
import json, os, urllib.request, urllib.error

KEY = os.environ["LITELLM_MASTER_KEY"]
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

def probe(label, path, body):
    req = urllib.request.Request(BASE + path, data=json.dumps(body).encode(),
                                 headers={"content-type": "application/json",
                                          "Authorization": "Bearer " + KEY})
    try:
        r = urllib.request.urlopen(req, timeout=180)
        d = json.load(r)
        txt = json.dumps(d)[:120]
        print(f"{label:<44} {r.status}  {txt}")
    except urllib.error.HTTPError as e:
        print(f"{label:<44} {e.code}  {e.read().decode()[:160]}")

BASE = "http://127.0.0.1:4000"
M = "deepseek-v41-flash"

probe("messages: pasted image block", "/v1/messages", {
    "model": M, "max_tokens": 64, "messages": [{"role": "user", "content": [
        {"type": "text", "text": "Say pong, then say whether you were given an image."},
        {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": PNG}}]}]})

probe("messages: image inside a tool_result", "/v1/messages", {
    "model": M, "max_tokens": 64, "messages": [
        {"role": "user", "content": [{"type": "text", "text": "read diagram.png"}]},
        {"role": "assistant", "content": [
            {"type": "tool_use", "id": "t1", "name": "Read", "input": {"file_path": "diagram.png"}}]},
        {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": [
            {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": PNG}}]}]}]})

probe("chat: image_url part", "/v1/chat/completions", {
    "model": M, "max_tokens": 64, "messages": [{"role": "user", "content": [
        {"type": "text", "text": "say pong"},
        {"type": "image_url", "image_url": {"url": "data:image/png;base64," + PNG}}]}]})

probe("chat: plain text (must be unaffected)", "/v1/chat/completions", {
    "model": M, "max_tokens": 16, "messages": [{"role": "user", "content": "say pong"}]})
