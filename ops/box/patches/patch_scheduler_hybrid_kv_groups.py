#!/usr/bin/env python3
"""
patch_scheduler_hybrid_kv_groups.py -- make vLLM's invalid-KV-block recovery
work on hybrid models that register more than one KV cache group.

THE BUG
  vllm/v1/core/sched/scheduler.py, _update_requests_with_invalid_blocks():

      # TODO (davidb): add support for hybrid memory allocator
      (req_block_ids,) = self.kv_cache_manager.get_block_ids(req_id)

  get_block_ids() returns one block-id list PER KV CACHE GROUP. That
  destructuring assumes exactly one. GLM-5.3-Flash registers FIVE (hybrid
  sparse MLA + KDA linear attention + KpoolTail):

      Registered KV caches: num_groups=5, num_segments=24, num_blocks=464

  so the moment this path runs it raises

      ValueError: too many values to unpack (expected 1)

  which is fatal to EngineCore, not to the request. Observed 2026-09-10
  07:13:11 UTC: one Mooncake load failure -> engine dead -> ~9 min outage.
  This path is ONLY reachable when an external KV connector reports a failed
  load, which is why it survived until Mooncake was enabled.

THE FIX
  Scan every group and truncate at the EARLIEST invalid block found across all
  of them. The asymmetry matters: truncating earlier than strictly necessary
  only costs recomputation, while truncating later would let the engine reuse a
  block whose KV load failed. Conservative is the safe direction here.

  For a single-group model the behaviour is identical to upstream.

Idempotent: refuses to double-apply, and verifies the result compiles.
"""
import ast
import sys

OLD = """            # TODO (davidb): add support for hybrid memory allocator
            (req_block_ids,) = self.kv_cache_manager.get_block_ids(req_id)
            # We iterate only over blocks that may contain externally computed
            # tokens
            req_num_computed_tokens = (
                request.num_computed_tokens - num_scheduled_tokens.get(req_id, 0)
            )

            req_num_computed_blocks = (
                req_num_computed_tokens + self.block_size - 1
            ) // self.block_size
            for idx, block_id in zip(range(req_num_computed_blocks), req_block_ids):
"""

NEW = '''            # PATCHED (hybrid KV groups): upstream destructured a single
            # group here -- "(req_block_ids,) = ..." -- which raises
            # "ValueError: too many values to unpack (expected 1)" on any model
            # registering more than one KV cache group. This one registers 5.
            # That exception is fatal to EngineCore, so a single failed Mooncake
            # load took the whole engine down.
            block_id_groups = self.kv_cache_manager.get_block_ids(req_id)
            # We iterate only over blocks that may contain externally computed
            # tokens
            req_num_computed_tokens = (
                request.num_computed_tokens - num_scheduled_tokens.get(req_id, 0)
            )

            req_num_computed_blocks = (
                req_num_computed_tokens + self.block_size - 1
            ) // self.block_size

            # Every group's blocks, as (idx, block_id), sorted by idx so the
            # EARLIEST invalid block across all groups is seen first. That
            # ordering is the whole point: the loop below truncates at the first
            # invalid block it meets, and truncating earlier than strictly
            # necessary only costs recomputation, whereas truncating later would
            # reuse a block whose KV load failed.
            #
            # For a single-group model this yields exactly upstream's sequence,
            # so behaviour there is unchanged.
            _pairs = [
                (idx, bid)
                for grp in block_id_groups
                for idx, bid in zip(range(req_num_computed_blocks), grp)
            ]
            _pairs.sort(key=lambda p: p[0])
            for idx, block_id in _pairs:
'''

REPL_EVICT_OLD = """                if evict_blocks:
                    blocks_to_evict.update(req_block_ids[idx:])
"""
REPL_EVICT_NEW = """                if evict_blocks:
                    # Evict from the truncation point in EVERY group, not just
                    # the first -- each group has its own blocks for this request.
                    for _grp in block_id_groups:
                        blocks_to_evict.update(_grp[idx:])
"""


def main(path: str) -> int:
    src = open(path).read()

    if "PATCHED (hybrid KV groups)" in src:
        print("  already patched; nothing to do")
        return 0

    for name, old in (("main block", OLD), ("evict block", REPL_EVICT_OLD)):
        if src.count(old) != 1:
            print(f"  ERROR: {name} anchor found {src.count(old)} times, expected 1", file=sys.stderr)
            print("  The upstream source has changed. Re-read the function before patching.", file=sys.stderr)
            return 1

    src = src.replace(OLD, NEW).replace(REPL_EVICT_OLD, REPL_EVICT_NEW)

    try:
        ast.parse(src)
    except SyntaxError as e:
        print(f"  ERROR: patched file does not parse: {e}", file=sys.stderr)
        return 1

    open(path, "w").write(src)
    print("  patched and parses cleanly")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1] if len(sys.argv) > 1 else "scheduler.py"))
