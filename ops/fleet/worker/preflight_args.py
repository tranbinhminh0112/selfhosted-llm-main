"""Check how systemd will hand VLLM_ARGS to docker, before any restart.

Read one token per line on stdin, produced by expanding $VLLM_ARGS. That
expansion is done by a SHELL, which keeps the literal quotes an expansion
produces; systemd's own ExecStart expansion strips them (docker inspect shows
the running container receiving {"kv_connector":...} unquoted). So the assertion
is not "the JSON is bare" -- an absolute check like that fails the known-good
kv-transfer-config too. It is: the new argument is shaped exactly like the JSON
arguments already proven on this box, and nothing split on whitespace.
"""
import json, sys

EXPECT = {"image": int(sys.argv[1])} if len(sys.argv) > 1 else {"image": 4}

toks = [l.rstrip("\n") for l in sys.stdin if l.strip()]
fail = []

def unquote(t):
    return t[1:-1] if len(t) >= 2 and t[0] == "'" and t[-1] == "'" else t

if "--language-model-only" in toks:
    fail.append("--language-model-only is still present")

if "--limit-mm-per-prompt" not in toks:
    fail.append("--limit-mm-per-prompt did not survive expansion")
else:
    i = toks.index("--limit-mm-per-prompt")
    if i + 1 >= len(toks):
        fail.append("--limit-mm-per-prompt has no value")
    else:
        val = toks[i + 1]
        print(f"  new arg : {val}")
        ref = None
        if "--kv-transfer-config" in toks:
            ref = toks[toks.index("--kv-transfer-config") + 1]
            print(f"  proven  : {ref[:60]}...")
        if val.startswith("--"):
            fail.append(f"value is another flag -- the JSON split: {val}")
        try:
            parsed = json.loads(unquote(val))
        except Exception as e:
            fail.append(f"value is not one whole JSON token ({e}): {val}")
        else:
            if parsed != EXPECT:
                fail.append(f"JSON parsed to {parsed}, expected {EXPECT}")
            else:
                print(f"  parses to: {parsed}")
        # Same shape as the argument already working in production.
        if ref is not None and (val.startswith("'") != ref.startswith("'")):
            fail.append(f"quoting differs from the proven arg: {val!r} vs {ref!r}")

# A whitespace split would leave an orphan fragment somewhere in the list.
for t in toks:
    if t.endswith("}'") and not t.startswith("'"):
        fail.append(f"orphan JSON fragment -- something split: {t}")

if fail:
    print("PREFLIGHT FAIL:")
    for f in fail:
        print("  -", f)
    sys.exit(1)
print("  PREFLIGHT OK")
