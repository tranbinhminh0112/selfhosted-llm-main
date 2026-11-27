"""Six DISTINCT colours, cap 4: which four actually reach the model?

If cap_images keeps the newest, the answer names the LAST four colours sent.

TWO THINGS THIS PROBE LEARNED THE HARD WAY, both of which made a working
pipeline look broken:

1. DO NOT send reasoning_effort=low with an image question. Same payload, same
   question: default effort answers "Green", effort low answers "Black". Low
   effort measurably degrades vision accuracy on this model.
2. DO NOT use identical images or ask for exact colour names. The model names
   saturated hues loosely -- a pure cyan reads as "Blue" on its own, magenta as
   "Purple" -- so an exact-match assertion fails on vocabulary while the pixels
   are arriving perfectly. Distinct colours and a human read of the ORDER is the
   signal; exact naming is not.

Earlier versions of this probe did both, reported "White"/"Black", and looked
like proof that multi-image was broken. It was not.
"""
import base64, json, os, struct, urllib.request, zlib
KEY = os.environ["LITELLM_MASTER_KEY"]
def png(rgb, size=96):
    raw = b"".join(b"\x00" + bytes(rgb) * size for _ in range(size))
    def ch(t, d):
        c = t + d
        return struct.pack(">I", len(d)) + c + struct.pack(">I", zlib.crc32(c))
    return (b"\x89PNG\r\n\x1a\n" + ch(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + ch(b"IDAT", zlib.compress(raw)) + ch(b"IEND", b""))
def blk(rgb):
    return {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                                        "data": base64.b64encode(png(rgb)).decode()}}
SEQ = [("red", (255,0,0)), ("green", (0,128,0)), ("blue", (0,0,255)),
       ("yellow", (255,255,0)), ("magenta", (255,0,255)), ("cyan", (0,255,255))]
def ask(label, n):
    cols = SEQ[:n]
    q = "List the colour of each image you can actually see, in order, comma separated."
    body = {"model": "deepseek-v41-flash", "max_tokens": 900,
            "messages": [{"role": "user", "content": [{"type": "text", "text": q}]
                          + [blk(c) for _, c in cols]}]}
    r = urllib.request.Request("http://127.0.0.1:4000/v1/messages", data=json.dumps(body).encode(),
        headers={"content-type": "application/json", "Authorization": "Bearer " + KEY})
    d = json.load(urllib.request.urlopen(r, timeout=300))
    txt = " ".join(b.get("text", "") for b in d["content"] if b["type"] == "text").strip()
    print(f"  sent   : {', '.join(n for n, _ in cols)}")
    print(f"  {label:<22} {txt[:90]!r}")
    print(f"  newest4: {', '.join(n for n, _ in cols[-4:])}\n")
ask("model sees", 4)
ask("model sees", 6)
