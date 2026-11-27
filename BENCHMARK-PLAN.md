# Deferred: Terminal-Bench / SWE-bench quality run

**Status: PARKED.** Deferred deliberately on 2026-09-08 — optimise throughput first,
then measure quality once. A full run costs 7–12 h; running it against a config we are
about to change wastes that.

## Why it is parked, not cancelled

An earlier partial run (terminus-2 scaffold, `reasoning_effort=high`, 20 of 89 tasks)
scored **11/16 resolved (69%)** against an official **84.3%** on Terminal-Bench 2.1.
That gap is NOT yet evidence of a problem — the comparison was not like-for-like:

1. **Scaffold mismatch.** Official 84.3% was measured inside the **Claude Code harness**.
   We ran `terminus-2`, a generic reference scaffold. Worth a large double-digit swing.
2. **We handicapped the model.** We passed `reasoning_effort=high`, but the chat template
   reads `reasoning_effort if reasoning_effort in ['low','high'] else 'max'` — so `max`
   is the real default and `high` is a step DOWN. The official number used the default.
3. **n too small.** 16 verified trials → SE ±11.6 pp. 84.3% is ~1.3 SE away, i.e.
   statistically indistinguishable. Also an alphabetical slice, not a random sample.

Ruled OUT as causes (measured, not assumed): 444× HTTP 200 vs 5× 400 / 2× 404,
**zero 500s, zero truncation, zero empty responses**. The serving stack was healthy.

## The run to execute later (everything is already staged on the box)

    # 1. server at the model's OWN default effort (NO --default-chat-template-kwargs)
    /opt/dlami/nvme/launch_glm_max.sh "<winning extra flags>" max

    # 2. optional supervisor for a long unattended run
    WD_EXTRA="<same extra flags>" setsid nohup /opt/dlami/nvme/watchdog.sh &

    # 3. smoke test the scaffold FIRST (2 tasks) before committing 7-12 h
    /opt/dlami/nvme/agentbench/run_tbench_cc.sh 2 2 cc-smoke

    # 4. the real run: full 89 tasks, Claude Code scaffold
    setsid nohup /opt/dlami/nvme/agentbench/run_tbench_cc.sh all 6 cc-max-full \
      > /opt/dlami/nvme/agentbench/cc-max-full.out 2>&1 &

    # 5. tally
    python3 /tmp/tally.py /opt/dlami/nvme/agentbench/jobs/cc-max-full
    python3 /opt/dlami/nvme/agentbench/summarize.py /opt/dlami/nvme/agentbench/jobs/cc-max-full

Concurrency is deliberately **6, not 10+**: the KV pool is ~1.02M tokens and agentic
contexts reach ~90K, so 10 concurrent (~900K) risks preemption thrashing near the ceiling.
6 is the configuration proven stable for over an hour under this exact load.
Revisit once the indexer-workspace patch frees memory.

## What this run is actually for

With scaffold and effort matched, the benchmark becomes **the test of the SM120 patch
stack**. Only two suspects survive a matched comparison:
  * our custom sm120 kernels (patch v1..v12), and
  * `--kv-cache-dtype fp8_e4m3` KV quantization.
If the matched run lands near 84.3%, the patch stack is vindicated. If it lands short,
the cheapest discriminator is one arm at `--kv-cache-dtype bf16`, which isolates
quantisation from kernels without touching the patches.

Also still queued behind this: `swe-bench/swe-bench-verified` via
`/opt/dlami/nvme/agentbench/run_swebench.sh`, and a `reasoning_effort` low/high/max arm.

## Files (all on the box, under the EPHEMERAL /opt/dlami/nvme — back these up)

    /opt/dlami/nvme/launch_glm_max.sh            server at effort=max, with --init
    /opt/dlami/nvme/watchdog.sh                  benchmark-duration supervisor
    /opt/dlami/nvme/agentbench/run_tbench_cc.sh  Claude Code scaffold runner
    /opt/dlami/nvme/agentbench/run_tbench.sh     terminus-2 runner
    /opt/dlami/nvme/agentbench/run_swebench.sh   SWE-bench Verified runner
    /opt/dlami/nvme/agentbench/llm.env           endpoint env for all agents
    /opt/dlami/nvme/agentbench/summarize.py      per-trial token spend
    /tmp/tally.py                                pass/fail tally  (in /tmp — recreate)
