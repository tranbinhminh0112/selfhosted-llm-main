#!/usr/bin/env python3
"""Turn an engine-fatal Mooncake assertion into a dropped KV save.

Run:  ./patch_mooncake_store_block_table.py            (writes the patched file
      next to the .orig, and refuses to run if the .orig has drifted)

WHAT IT FIXES
-------------
2026-09-17 04:33:19 UTC, after ~20 h of uptime, EngineCore died on:

    mooncake/store/scheduler.py:433 in _apply_current_save_block_ids
        assert block_ids is not None
    AssertionError: Missing current block table for store request
                    chatcmpl-8567da86fb099d1f-92d2c87b

vLLM shuts down cleanly when its engine core dies, so the container exited 0 and
looked like a graceful stop. It was a 7-minute engine outage, and 13 minutes for
the team once LiteLLM's cooldown is counted.

THE BUG: the producer and the consumer of the snapshot disagree about who needs
one. The core builds it in v1/core/sched/scheduler.py (~line 1294) for:

    * every newly scheduled request
    * cached requests ONLY WHERE `new_block_ids` IS TRUTHY
    * requests with a Mamba boundary-state offload that are still live

The Mooncake connector then requires an entry for EVERY save job -- while its own
comment, ~80 lines above the assert, states the case the core's filter excludes:

    # A block is usually allocated before the step that fills it, so reaching a
    # save boundary does not imply that this step has new block ids.

So a running request that crosses a save chunk boundary during a step that
allocated it nothing is emitted as a save and omitted from the snapshot. Rare --
once in ~20 h of production traffic -- because it needs that exact coincidence.

WHY DROP THE SAVE RATHER THAN FALL BACK TO THE MIRROR
-----------------------------------------------------
The obvious alternative is to reuse `tracker.allocated_block_ids`, the
append-only mirror this snapshot mechanism was introduced to replace. Do not.
The mirror is stale precisely after preemption and CoW, so a fallback could hand
the worker block ids that now belong to a DIFFERENT request, and the worker DMAs
KV out of them. That is how 2026-09-10 produced garbage output that then
persisted in the prefix cache -- wrong KV is far more expensive than absent KV.

Dropping the save costs one KV cache entry that will not be there on a later
prefix hit. The tracker has already counted those tokens as saved, so the chunk
is not retried; the hole is permanent for that request and invisible otherwise.

NOT FIXED HERE: the core could include any request that crosses a save boundary
in its snapshot. That belongs upstream -- and note the core's filter is a
deliberate optimisation, not an oversight: `get_block_ids()` copies the whole
block table, which at 512K context is thousands of ids per request per step.
Making it unconditional would be a real regression on long contexts.
"""
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
ORIG = HERE / "mooncake_store_scheduler.py.orig"
OUT = HERE / "mooncake_store_scheduler.py"

# Matched verbatim against the pinned image. If this no longer matches, the file
# changed and the patch MUST be re-reviewed rather than force-applied.
TARGET = '''        block_state = scheduler_output.kv_connector_block_state
        assert block_state is not None, (
            "Current block tables are required for Mooncake store jobs"
        )
        for req_meta in save_metas:
            block_ids = block_state.block_ids.get(req_meta.req_id)
            assert block_ids is not None, (
                f"Missing current block table for store request {req_meta.req_id}"
            )
            req_meta.block_ids = block_ids
'''

REPLACEMENT = '''        block_state = scheduler_output.kv_connector_block_state
        if block_state is None:
            # PATCHED (see patch_mooncake_store_block_table.py). Upstream
            # asserts here. Without a snapshot there is no safe block table to
            # save from, so drop the saves and keep serving.
            for req_meta in save_metas:
                _drop_unsnapshotted_save(req_meta, "no block-state snapshot")
            return
        for req_meta in save_metas:
            block_ids = block_state.block_ids.get(req_meta.req_id)
            if block_ids is None:
                # PATCHED. The core snapshots cached requests only when the step
                # gave them NEW blocks, but a request can cross a save boundary
                # in a step that allocated it nothing -- as the comment in
                # build_connector_meta above already says. Upstream asserted,
                # which kills EngineCore and the whole server with it.
                _drop_unsnapshotted_save(req_meta, "absent from the core snapshot")
                continue
            req_meta.block_ids = block_ids
'''

HELPER = '''

# --- PATCHED: added by patch_mooncake_store_block_table.py -------------------
# Counter rather than a line per occurrence: this fires inside the scheduler's
# hot loop, and a request that hits it once tends to hit it again.
_DROPPED_SAVES: dict = {}
_DROP_LOG_EVERY = 100


def _drop_unsnapshotted_save(req_meta, why: str) -> None:
    """Abandon one KV save whose block table the core did not snapshot.

    Costs a cache entry. The alternative upstream chose -- asserting -- costs
    the engine, every in-flight request on it, and a ~6 minute reload.
    """
    req_meta.can_save = False
    req_meta.boundary_state_offloads = None
    seen = _DROPPED_SAVES[why] = _DROPPED_SAVES.get(why, 0) + 1
    if seen == 1 or seen % _DROP_LOG_EVERY == 0:
        logger.warning(
            "mooncake store: dropped KV save for request %s (%s) x%d -- "
            "patched from an engine-fatal assert",
            req_meta.req_id,
            why,
            seen,
        )
# --- end PATCHED ------------------------------------------------------------
'''

ANCHOR = "logger = init_logger(__name__)\n"


def main() -> int:
    src = ORIG.read_text()
    if src.count(TARGET) != 1:
        print(f"REFUSING: the assert block matched {src.count(TARGET)} times, not 1.\n"
              "The image's copy of this file changed -- re-review the patch.", file=sys.stderr)
        return 1
    if src.count(ANCHOR) != 1:
        print(f"REFUSING: logger anchor matched {src.count(ANCHOR)} times, not 1.", file=sys.stderr)
        return 1
    out = src.replace(TARGET, REPLACEMENT).replace(ANCHOR, ANCHOR + HELPER)
    OUT.write_text(out)
    print(f"wrote {OUT} ({len(out.splitlines())} lines, was {len(src.splitlines())})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
