#!/usr/bin/env python3
"""Merge model_prices_overlay.json into LiteLLM's bundled catalogue, in place.

Run ON the hub:
    python3 build-model-prices.py --overlay model_prices_overlay.json

WHAT IT DOES
------------
LiteLLM prices a request by looking the model up in its bundled catalogue. A
self-hosted model is not in that catalogue, and a MISSING ENTRY DOES NOT WARN --
it records $0 spend silently. So the container runs with
LITELLM_LOCAL_MODEL_COST_MAP=True and a copy of the catalogue, extended with our
two entries, bind-mounted over the bundled one.

This script produces that copy: it reads the CONTAINER'S OWN bundled catalogue
(so an upgrade is picked up), applies the overlay key-by-key, and writes the
result. Fields it is not told about are preserved, which is why the overlay only
has to carry the three numbers we actually decided.

WRITES IN PLACE, ON PURPOSE
---------------------------
The target is a BIND-MOUNTED FILE. Docker binds a file by inode, so any write
that replaces the inode -- mv, install, sed -i, or a naive open(...,'w') via a
temp file and rename -- is invisible to the running container, which keeps
reading the original. That failure is silent and convincing: the file on disk is
correct, `docker exec cat` can even look right if you check the wrong path. This
opens the existing file and truncates it, keeping the inode.

The container still has to be restarted afterwards: the catalogue is read into
memory at startup. Use ops/box/ZERO-DOWNTIME-LITELLM.md so that restart costs
nobody a request.
"""
import argparse
import json
import pathlib
import shutil
import subprocess
import sys

CONTAINER = "llmstack_litellm"
BUNDLED = "/app/.venv/lib/python3.13/site-packages/litellm/model_prices_and_context_window_backup.json"
TARGET = "/opt/llmstack/model_prices.json"


def bundled_catalogue() -> dict:
    """The catalogue as the CURRENT image ships it, not as we last saved it."""
    out = subprocess.run(["docker", "exec", CONTAINER, "cat", BUNDLED],
                         capture_output=True, text=True)
    if out.returncode != 0:
        # The bind mount already shadows the bundled path, so on a box that has
        # been built once this read returns our own merged file. That is fine --
        # merging is idempotent -- but say so rather than looking like it worked
        # for a reason it did not.
        print("  note: could not read the bundled catalogue from the container; "
              "falling back to the existing target file", file=sys.stderr)
        return json.loads(pathlib.Path(TARGET).read_text())
    return json.loads(out.stdout)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--overlay", required=True)
    ap.add_argument("--target", default=TARGET)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()

    overlay = json.loads(pathlib.Path(a.overlay).read_text())
    overlay.pop("_comment", None)
    catalogue = bundled_catalogue()

    print(f"  catalogue: {len(catalogue):,} entries")
    for name, fields in overlay.items():
        entry = dict(catalogue.get(name, {}))
        before = {k: entry.get(k) for k in fields}
        entry.update(fields)
        catalogue[name] = entry
        verb = "update" if before and any(v is not None for v in before.values()) else "add"
        print(f"  {verb:6s} {name}")
        for k, v in fields.items():
            print(f"         {k}: {before.get(k)} -> {v}")

    if a.dry_run:
        print("  --dry-run: nothing written")
        return 0

    target = pathlib.Path(a.target)
    if target.exists():
        shutil.copy2(target, str(target) + ".bak")
        print(f"  backup: {target}.bak")

    # Truncate-in-place: keep the inode so the bind mount still resolves.
    blob = json.dumps(catalogue, indent=2)
    with open(target, "r+", encoding="utf-8") as fh:
        fh.seek(0)
        fh.write(blob)
        fh.truncate()
    print(f"  wrote {target} ({len(blob):,} bytes, inode preserved)")

    # Prove the container sees it through the mount, not just the host.
    check = subprocess.run(
        ["docker", "exec", CONTAINER, "python", "-c",
         f"import json;d=json.load(open({BUNDLED!r}));"
         f"print(' '.join(f'{{k}}={{d[k][\"input_cost_per_token\"]}}' for k in {list(overlay)!r}))"],
        capture_output=True, text=True)
    print("  container sees:", (check.stdout or check.stderr).strip()[:200])
    print("\n  Restart LiteLLM to load it -- the catalogue is read at startup.")
    print("  Use ops/box/ZERO-DOWNTIME-LITELLM.md so nobody loses a request.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
