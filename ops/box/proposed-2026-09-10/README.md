# Proposed change set — 2026-09-10 (not applied until approved)

`apply-on-box.sh` performs, in one ~10 min window:

| Step | Change | Why |
|---|---|---|
| master | `-default_kv_lease_ttl=120s` (was 10 s) | reads hit 18.8 s p90; lease shorter than a read = evicted-and-reused memory returned as valid KV |
| master | `-allow_evict_soft_pinned_objects=false` | never evict what a request is about to read |
| client | `global_segment_size` 192gb → 128gb (512 GB) | 768 GB left no room for the 306 GB model in page cache; watermark churn was 2,460 keys / 80 s |
| engine | `kv_load_failure_policy: recompute` | a failed DRAM read recomputes instead of failing the user's request; **requires the hybrid-KV scheduler patch** (checked) |
| engine | `VLLM_SERVER_DEV_MODE=1` | mounts `POST /reset_prefix_cache?reset_external=true` so a poisoned cache can be flushed without a restart next time |

Failure direction after this: with long leases a full store may refuse *puts*
(alloc failure, logged) rather than serve wrong bytes. That is the correct
direction. Watch `master_put_start_alloc_failures_total` and the store size.

**Rollback:** the two `.bak-20260910*` files, and re-run the previous
`docker run` (flags `-port 50051 -allocation_strategy local_first` only).

Deliberately NOT in this change: switching the grammar backend to `guidance`.
The xgrammar FSM failures are real (0.27% of Claude Code requests) but were
shown not to be this incident — keep the change attributable.

## What actually happened on the night of 2026-09-10

The run died after step 2: the verification `docker logs | grep` matched nothing
4 s after container start, `grep` exited 1, and `set -o pipefail` turned that
into a fatal error. Steps 3-5 never ran and the engine stayed stopped overnight.
The recreated master also lacked `--gpus all`, so on the next boot it
crash-looped with `libcuda.so.1: cannot open shared object file` (exit 127) and
`wait-for-mooncake-master.sh` correctly held the engine back.

Fixed 2026-09-11 ~02:47 UTC: steps 3-4 re-applied standalone before the engine's
first start, master recreated via `ops/box/mooncake-master.sh` (now the only
sanctioned way), engine started 02:48:02 on the patched unit. Script corrected.

**Applied and verified 2026-09-11, 02:47–02:59 UTC.** Engine healthy at
02:57:01 with `NRestarts=0`, zero errors; `kv_load_failure_policy='recompute'`
in the engine args; flush route mounted; master `leader/serving` with
`lease=120000 ms`, no eviction of pinned keys; store cap 512 GB, 4 clients;
host 37 G used / 962 G available (was 739 G / 11 G). Canary completion 1.7 s.
Headless Claude Code tool test: 5 turns, 4 tools, correct, no FSM or error
lines. Remaining confirmation is the teammate re-running the prompt that
garbled in the poisoned session.
