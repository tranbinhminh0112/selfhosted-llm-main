"""Does the model actually SEE the image, or merely accept the request?

A 200 proves only that nothing rejected it. This sends a solid-colour PNG and
asks what colour it is: a wrong answer means the pixels are not reaching the
model, which a status code cannot tell you.

Run inside the LiteLLM container (reads the master key from its env).
"""
import base64, json, os, struct, urllib.error, urllib.request, zlib

KEY = os.environ["LITELLM_MASTER_KEY"]
BASE, M = "http://127.0.0.1:4000", "deepseek-v41-flash"


def png(rgb, size=96):
    """Minimal solid-colour PNG, no PIL."""
    raw = b"".join(b"\x00" + bytes(rgb) * size for _ in range(size))
    def chunk(tag, data):
        c = tag + data
        return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c))
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw))
            + chunk(b"IEND", b""))


def ask(label, colour, rgb):
    b64 = base64.b64encode(png(rgb)).decode()
    body = {"model": M, "max_tokens": 200, "messages": [{"role": "user", "content": [
        {"type": "text", "text": "What colour is this image? Answer with one word."},
        {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": b64}}]}]}
    req = urllib.request.Request(BASE + "/v1/messages", data=json.dumps(body).encode(),
                                 headers={"content-type": "application/json",
                                          "Authorization": "Bearer " + KEY})
    try:
        d = json.load(urllib.request.urlopen(req, timeout=240))
    except urllib.error.HTTPError as e:
        print(f"{label:<22} HTTP {e.code}  {e.read().decode()[:150]}")
        return
    text = " ".join(b.get("text", "") for b in d["content"] if b["type"] == "text").strip()
    hit = colour in text.lower()
    print(f"{label:<22} {'SEES IT' if hit else 'WRONG/BLIND'}  -> {text[:90]!r}")


ask("solid blue", "blue", (0, 0, 255))
ask("solid red", "red", (255, 0, 0))

# The cap: 4 allowed, a 5th must be refused with an actionable message.
imgs = [{"type": "image", "source": {"type": "base64", "media_type": "image/png",
         "data": base64.b64encode(png((0, 255, 0), 32)).decode()}} for _ in range(5)]
body = {"model": M, "max_tokens": 32, "messages": [{"role": "user",
        "content": [{"type": "text", "text": "how many images?"}] + imgs}]}
req = urllib.request.Request(BASE + "/v1/messages", data=json.dumps(body).encode(),
                             headers={"content-type": "application/json",
                                      "Authorization": "Bearer " + KEY})
try:
    urllib.request.urlopen(req, timeout=240)
    print(f"{'5 images (cap is 4)':<22} ACCEPTED -- cap not enforced")
except urllib.error.HTTPError as e:
    msg = e.read().decode()
    print(f"{'5 images (cap is 4)':<22} {e.code}  {'cap enforced' if 'image' in msg else msg[:80]}")

# Text must be completely unaffected.
body = {"model": M, "max_tokens": 16, "messages": [{"role": "user", "content": "say pong"}]}
req = urllib.request.Request(BASE + "/v1/chat/completions", data=json.dumps(body).encode(),
                             headers={"content-type": "application/json",
                                      "Authorization": "Bearer " + KEY})
print(f"{'plain text':<22} {urllib.request.urlopen(req, timeout=120).status}")
