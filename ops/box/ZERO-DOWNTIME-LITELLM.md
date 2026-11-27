# Changing LiteLLM without interrupting the team

Executed and verified on 2026-09-21 09:20–09:27 UTC to ship the two hook fixes
(`clamp_reasoning_effort.py`, `cap_images.py`) while the endpoint was serving
8–26 requests/minute. **Zero connection errors, zero 5xx, zero dropped streams.**
Every command below was actually run, in this order; this is a record, not a
proposal.

## Why a restart is not good enough

LiteLLM imports its callbacks at process start, so new hook code needs the
process re-executed. `docker compose restart litellm` costs ~12 s of 502s *and*
every in-flight stream — and an agentic turn that dies mid-stream is a lost turn,
not a retry. At 20 engineers that is several people losing work to a change that
does not have to be disruptive at all.

`nginx -s reload` is the lever: new connections go to new workers, old workers
finish what they are already serving and then exit. So put a second LiteLLM
behind nginx, reload onto it, rebuild the real one, reload back.

## The two traps

1. **Inode.** `nginx.conf` and the hook files are bind-mounted *files*. Docker
   binds a file by inode, so `scp`, `install`, `mv` and `sed -i` all replace the
   inode and are INVISIBLE to the running container — the trap that made the
   Prometheus fix look like it had failed (FINDINGS 2026-09-21). Every write here
   uses `tee`, which truncates in place and keeps the inode. Verify with
   `stat -c %i` before and after.
2. **`--force-recreate` without `--no-deps` recreates `litellm-db` too**, because
   `up <service>` brings up its dependencies. That would bounce Postgres under
   the container currently serving live traffic. Always `--no-deps`, and prove it
   with `--dry-run` first.

## The procedure

```bash
cd /opt/llmstack

# 0. Record what you are about to change, so "unchanged" is checkable later.
sha256sum nginx.conf clamp_reasoning_effort.py cap_images.py
stat -c "%i %n" nginx.conf clamp_reasoning_effort.py cap_images.py

# 1. Back up, then write the new files IN PLACE. The running process has already
#    imported the old code, so this does not change live behaviour yet.
sudo cp -p clamp_reasoning_effort.py clamp_reasoning_effort.py.bak-<date>
sudo tee clamp_reasoning_effort.py < /tmp/clamp_reasoning_effort.py > /dev/null
#    verify: sha256 matches the repo AND the inode is unchanged.

# 2. Pre-flight the new code with the container's own interpreter, BEFORE
#    anything depends on it. A syntax error here would otherwise stop LiteLLM
#    from starting at all, and `restart: unless-stopped` would loop on it.
docker exec -w /app llmstack_litellm /app/.venv/bin/python \
    -c "import clamp_reasoning_effort, cap_images"

# 3. Generate the temp service from the compose file -- never hand-written, so
#    it cannot drift. Secrets stay as ${VAR} and are resolved by compose.
python3 /tmp/gen_override.py      # copies services.litellm, drops ports/depends_on

# 4. Start it and wait for readiness FROM NGINX'S OWN NAMESPACE, which also
#    proves DNS resolves the way nginx will resolve it at reload.
docker compose -f docker-compose.yml -f docker-compose.bluegreen.yml \
    up -d --no-deps litellm-temp
docker exec llmstack_nginx wget -qO- http://litellm-temp:4000/health/readiness

# 5. Prove the fix on the new container and regression-check the live paths
#    BEFORE any traffic moves. Nothing is flipped yet; a failure here costs
#    nothing but a `docker compose rm`.

# 6. Flip, validating the config before reloading it.
sed "s|server litellm:4000;|server litellm-temp:4000;|" nginx.conf > /tmp/n
sudo tee nginx.conf < /tmp/n > /dev/null
docker exec llmstack_nginx nginx -t && docker exec llmstack_nginx nginx -s reload

# 7. WAIT FOR THE DRAIN before touching the old container. This is the whole
#    point; without it this is just a restart with extra steps. Draining workers
#    retitle themselves, so they are countable:
until [ "$(docker top llmstack_nginx | grep -c 'shutting down')" = 0 ]; do sleep 5; done
#    Bounded by the longest open agentic turn (proxy_read_timeout is 3600s), so
#    it can be minutes. It was 5 s on the day.

# 8. Rebuild the real service while nobody is routed to it.
docker compose -f docker-compose.yml -f docker-compose.bluegreen.yml \
    up -d --no-deps --force-recreate --dry-run litellm     # confirm scope
docker compose -f docker-compose.yml -f docker-compose.bluegreen.yml \
    up -d --no-deps --force-recreate litellm

# 9. Flip back, drain again, then remove the temp container and the override.
#    nginx.conf must end up BYTE-IDENTICAL to step 0.
docker compose -f docker-compose.yml -f docker-compose.bluegreen.yml rm -sf litellm-temp
```

## Verification that actually proves something

- **A/B the same request against old and new** before flipping. On the day:
  `/v1/responses` with `reasoning:{effort:medium}` → old `400`, new `200`.
- **Regression-check every path that serves today**, not just the one you fixed:
  `/v1/chat/completions` (12k req/week), `/v1/messages` (Claude Code), and
  `chat/completions` with `reasoning_effort: medium` (the original hook path).
- **Count errors in the window from the spend table, not from a feeling.** Filter
  out the baseline: 400s are normal here, and so — until `access/claude-sh` is
  redistributed — are this box's steady drip of 403s. What must be zero is
  connection errors and 5xx.

```sql
SELECT date_trunc('minute', "startTime") AS minute, count(*) AS total,
       count(*) FILTER (WHERE metadata->'error_information'->>'error_code'
                        NOT IN ('400','403','404')) AS real_errors
FROM "LiteLLM_SpendLogs"
WHERE "startTime" BETWEEN <start> AND <end> GROUP BY 1 ORDER BY 1;
```

## What this does NOT cover

The engine. A vLLM restart reloads ~500 GB of weights and is ~6 minutes of 502s
no matter what; there is no second engine to flip to. Model-config changes that
only touch `litellm-config.yaml` can use this same procedure.
