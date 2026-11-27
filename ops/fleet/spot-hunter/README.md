# spot-hunter

Keeps up to `max_workers` spot GPU workers (g7e.24xlarge / p5.48xlarge) running in
whichever region+AZ currently has capacity, registered as extra deployments of
`glm-5-3-flash` / `glm-5-3-flash-fast` behind the Tokyo LiteLLM. Runs on the Tokyo
box as a systemd service (one tick every 5 min); the client path is unchanged.

Files: `hunter.py` (single-file CLI), `fleet.example.yaml` (policy), `spot-hunter.service`,
`requirements.txt`, `tests/test_hunter.py`. Network/IAM/launch templates: `ops/fleet/terraform`.
Worker side (bootstrap, drain-aware nginx, spot watcher): `ops/fleet/worker`.

## One tick

```
a. inventory   describe-instances (tag glm-role=worker + glm-fleet) in every region;
               our spot requests (tagged, or whose instance is one of ours);
               GET http://<private-ip>:8001/health (3 s) on running+ready workers
b. reconcile   GET /model/info -> deployments we own (ids i-xxxx and i-xxxx-fast)
                 worker running + glm-state=ready + /health 200   -> present & unblocked (/model/new, /model/unblock)
                 worker ec2 `stopping` or /health 503 (draining)  -> /model/block
                 anything else (stopped, terminated, booting, failed, unreachable, gone) -> /model/delete
c. budget      spend = sum(latest spot price of pending/running workers)
               if spend < budget AND pending+running+open-requests < max_workers:
                 rank every (region, AZ, type) pool, launch the top one (one per tick)
d. hygiene     running + booting/untagged for > boot_timeout_min -> stop + tag glm-state=failed:boot-timeout
               running + glm-state=failed:*                     -> stop (same tag kept)
               our spot request whose instance sat stopped > stale_request_hours -> cancel + terminate
e. outputs     <targets_dir>/workers.json (prometheus file_sd), <targets_dir>/hunter.prom,
               and the same text on --serve-metrics 172.17.0.1:9105 /metrics
```

Ranking: placement score (1-10, `GetSpotPlacementScores`, single AZ, capacity 1) desc,
then `capacity_units / spot price` desc, then `region_priority` order. A pool is listed
but ineligible when: no subnet or launch template for it in `fleet-infra.json`
(`no-infra`), no price returned (`no-price`), price > `types.<t>.max_price`
(`over-max-price`), or `spend + price > budget` (`over-budget`). Scores are requested
once per instance type across all regions -- the API allows 10 distinct
configurations per 24 h, and a configuration is (instance types, target capacity);
one call per region x type would be 12. The response carries AZ *ids*; they are mapped
to names with `describe_availability_zones`.

Launch = `run_instances(LaunchTemplate=<profile LT of that region>, SubnetId=<AZ subnet>,
MinCount=MaxCount=1, TagSpecifications=[instance: glm-launched-by=hunter,
glm-launched-at=<iso>, glm-state=booting; spot-instances-request: same provenance])`.
Everything else (AMI, user-data, instance profile, `glm-role/glm-profile/glm-fleet`
tags, persistent spot request with `stop` interruption behaviour) comes from the
launch template. `glm-state=booting` is seeded by the hunter so the boot-timeout rule
also catches a bootstrap that dies before tagging itself; the bootstrap overwrites it
with `ready` / `failed:<reason>`.

Worker deployments copy the Tokyo entries of `litellm_config` verbatim (provider prefix
`hosted_vllm/`, `api_key: none`, `rpm`, pricing in both `litellm_params` and
`model_info`, `supported_endpoints`, the fast lane's `extra_body`) and set:
`api_base=http://<ip>:8001/v1`, `max_parallel_requests` = the profile's value for the
main lane (32 g7e / 64 p5; the fast lane keeps Tokyo's 4), `model_info.id=<instance-id>[-fast]`,
`cooldown_time: 300`, `allowed_fails_policy: {InternalServerErrorAllowedFails: 0}`,
`box`, `region`, `az`, `profile`, `instance_type`. The Tokyo primary (`glm-primary`,
`glm-primary-fast`, YAML) is never touched: the hunter only manages ids matching
`^i-[0-9a-f]+(-fast)?$`.

## LiteLLM endpoints (1.100.0, read from the installed package on the box, 2026-09-12)

`litellm/proxy/management_endpoints/model_management_endpoints.py`:

| call | body | effect |
|---|---|---|
| `POST /model/new` | `Deployment{model_name, litellm_params{model,...}, model_info{id,...}}` | `_add_model_to_db` writes `model_id = model_info.id` when supplied (`ModelInfo` generates a uuid only when `id` is None), then `proxy_config.add_deployment` reloads the router |
| `POST /model/delete` | `ModelInfoDelete{id}` | deletes the DB row, then `llm_router.delete_deployment(id)` under `MODEL_RECONCILE_LOCK` |
| `POST /model/block` | `BlockModelRequest{model_id}` | sets `LiteLLM_ProxyModelTable.blocked=True` (DB-stored models only; 400 for YAML models), reloads |
| `POST /model/unblock` | `BlockModelRequest{model_id}` | `blocked=False`, reloads |
| `GET /model/info` | -- | `{"data": [{model_name, litellm_params, model_info{id, db_model, blocked, ...}}]}` |

Block is real, not cosmetic: `proxy_server.get_model_info_with_id` stamps
`model_info["blocked"]` on every DB row at load, and `router._filter_blocked_deployments`
(router.py:12926) drops `model_info.blocked is True` on every routing entry point
(sync/async, pass-through, retry and health helpers), so a blocked worker receives no
new requests while its row -- and so its cooldown/affinity state -- is kept. `store_model_in_db: true`
is required for all four writes (`/model/new` returns 500 otherwise).

## Config (`/opt/llmstack/fleet.yaml`, see `fleet.example.yaml`)

| key | meaning |
|---|---|
| `budget_usd_per_hour` | cap on the sum of the current spot price of pending+running workers; `0` = never launch |
| `max_workers` | cap on pending+running workers + unfulfilled requests; `0` = never launch |
| `regions` | inventoried and scored; launched into only where `fleet-infra.json` has infra |
| `region_priority` | tie-break (closest to the hub first); `[0]` is where placement scores are requested |
| `types.<type>` | `profile` (LT key + `glm-profile` tag), `capacity_units` (relative throughput), `max_price` ($/h ceiling per pool), `max_parallel_requests` (vLLM `--max-num-seqs`) |
| `litellm_url`, `litellm_config` | management API and the YAML whose Tokyo entries are the deployment template |
| `boot_timeout_min` | 30: healthy boot is 15-20 min |
| `stale_request_hours` | 6: how long a stopped worker may wait for its AZ to come back before it is replaced |
| `interval_seconds` | documented period; the unit passes `--interval 300` explicitly |
| `targets_dir` | where `workers.json` and `hunter.prom` are written |

Master key: env `LITELLM_MASTER_KEY` (never in the YAML). AWS credentials: the Tokyo
instance profile with role `glm-fleet-hunter` (`ops/fleet/terraform/iam.tf`):
`ec2:Describe*`, `GetSpotPlacementScores`, `DescribeSpotPriceHistory`,
`DescribeAvailabilityZones`, `RunInstances` + `CreateTags` constrained to the fleet
launch templates / `glm-fleet` tag, `StopInstances` / `TerminateInstances` /
`CancelSpotInstanceRequests` conditioned on `glm-role=worker`, `iam:PassRole` for
`glm-worker`. No credentials exist on any developer machine; the hunter only runs on the hub.

## Install on the hub

```sh
# 1. code + venv (DLAMI python3; boto3 may already be there, the venv pins it anyway)
sudo python3 -m venv /opt/llmstack/hunter-venv
sudo /opt/llmstack/hunter-venv/bin/pip install -r ops/fleet/spot-hunter/requirements.txt
sudo install -m 0755 ops/fleet/spot-hunter/hunter.py /opt/llmstack/hunter.py
printf '#!/bin/sh\nexec /opt/llmstack/hunter-venv/bin/python3 /opt/llmstack/hunter.py "$@"\n' | sudo tee /usr/local/bin/spot-hunter >/dev/null
sudo chmod 0755 /usr/local/bin/spot-hunter

# 2. policy + infra (terraform output from ops/fleet/terraform, applied by the owner)
sudo cp ops/fleet/spot-hunter/fleet.example.yaml /opt/llmstack/fleet.yaml   # then edit
terraform -chdir=ops/fleet/terraform output -json fleet | sudo tee /opt/llmstack/fleet-infra.json >/dev/null
sudo mkdir -p /opt/llmstack/prometheus-targets

# 3. LiteLLM must have general_settings.store_model_in_db: true (ops/box/litellm/litellm-config.yaml)

# 4. unit
sudo install -m 0644 ops/fleet/spot-hunter/spot-hunter.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now spot-hunter.service
journalctl -u spot-hunter -f
```

`EnvironmentFile=/opt/llmstack/.env` is the whole stack's secret file (DB password,
Langfuse keys, ...), not only the master key: the unit runs as root anyway (it needs
`/opt/llmstack` writes) and the program never logs a LiteLLM response unredacted
(`sk-...` is replaced before any log line). Split the file if that ever changes.

`fleet-infra.json` shape (one object per region): `{"<region>": {"vpc_cidr", "sg_id",
"subnets_by_az": {"<az>": "subnet-..."}, "launch_templates": {"<profile>": {"id": "lt-...", "name"}}}}`.
Re-export it after every `terraform apply` that adds a region or profile.

## Dry runs

```sh
# read-only tick: inventory, what reconcile WOULD do (journal), the ranked table and the
# exact run_instances call. Nothing is launched, registered, stopped or written.
sudo -E /usr/local/bin/spot-hunter --config /opt/llmstack/fleet.yaml --dry-run
# just the table (no LiteLLM call at all)
/usr/local/bin/spot-hunter --rank-only
# machine-readable (workers, candidates with drop reasons, run_instances kwargs, hygiene plan)
/usr/local/bin/spot-hunter --dry-run --json | jq '.candidates[] | select(.reason=="")'
# a real single tick (what the service does every 300 s)
sudo -E /usr/local/bin/spot-hunter --once
```

Table columns: `score units/$ price region az type status`, status `OK` or the drop
reason. The plan's checks map to: `--dry-run` lists every scored pool; `budget_usd_per_hour: 0`
launches nothing; a budget above one g7e price launches exactly one in the top row;
`max_workers` reached never launches.

## Pausing / shrinking the fleet

- `budget_usd_per_hour: 0` (or `max_workers: 0`): **drain by attrition** -- nothing new is
  launched, running workers stay registered and serve until they are interrupted, then
  are not replaced; stale requests are still cancelled after `stale_request_hours`.
- Retire one worker now: `aws ec2 stop-instances --instance-ids i-...` (from the owner's
  credentials) -- the next tick sees `stopping` (block) then `stopped` (delete);
  or `touch /run/llm/drain` on the worker for a graceful drain (503 -> block).
- Stop everything now: set both to 0, then stop/terminate the workers by hand; the hunter
  deletes their deployments and cancels their requests as they go.
- Stop the hunter itself (`systemctl stop spot-hunter`): LiteLLM keeps the last
  registered set; a dead worker then costs one cooldown (300 s) per failed request
  until someone deletes it, so prefer the budget knobs.

Edits to `fleet.yaml` need `systemctl restart spot-hunter` (the config is read at start).

## Metrics

Written to `<targets_dir>/hunter.prom` every tick and served on `172.17.0.1:9105/metrics` (docker0, so the Prometheus container can reach it)
(the `glm-fleet` job in `ops/box/prometheus.yml` scrapes `172.17.0.1:9105`, next to the
`file_sd_configs` for `vllm` pointing at `<targets_dir>/workers.json`). Why not a textfile
collector: there is no node_exporter on the box and the metrics-only policy rules out
exposing files through the client nginx; the stdlib server binds loopback only.

| metric | labels | meaning |
|---|---|---|
| `glm_fleet_workers` | `state` = serving, draining, booting, ready (tagged ready but unhealthy), failed, untagged, pending, stopping, stopped, terminated | worker count per state |
| `glm_fleet_spend_usd_per_hour` | | sum of current spot prices of pending+running workers |
| `glm_fleet_budget_usd_per_hour`, `glm_fleet_max_workers` | | the config caps |
| `glm_fleet_last_tick_timestamp` | | unix time of the last completed tick (alert if stale > 15 min) |
| `glm_fleet_launches_total` | | launches since the process started |
| `glm_fleet_litellm_up` | | 0 when the last reconcile could not reach LiteLLM |
| `glm_fleet_candidates` | `region, az, type, eligible` | placement score of every scored pool (only when a launch was considered or in dry runs) |
| `glm_fleet_spot_price` | `region, az, type` | latest spot price per pool |

`workers.json` (file_sd) lists every running worker with a private IP as
`<ip>:8001` with labels `box=<instance-id>`, `region`, `az`, `type`, `profile` -- the
Tokyo primary stays a static target with `box=primary`. A booting worker shows `up=0`
until vLLM answers; that is the useful signal, so it is not filtered.

## Failure modes

| situation | behaviour |
|---|---|
| LiteLLM down / 401 | reconcile skipped, `glm_fleet_litellm_up 0`, one error line; ranking, launch and hygiene still run; next tick retries |
| a single `/model/*` call fails | logged (redacted), the other actions proceed, retried next tick |
| `fleet-infra.json` missing or invalid | every pool is `no-infra`; "refusing to launch"; everything else runs |
| region API error (throttle, IAM) | that region's prices/scores are missing this tick (`no-price` / not listed), others unaffected |
| `run_instances` fails (no capacity after all, LT missing) | error line, `launches_total` unchanged, retried next tick with fresh scores |
| worker never reaches `ready` | stopped + `failed:boot-timeout` after 30 min; its persistent request is cancelled and the instance terminated after 6 h stopped |
| worker interrupted | watcher drains (503) -> block; `stopping/stopped` -> delete; request restarts it when capacity returns -> re-added when healthy; if the AZ stays dry the budget slot is freed after `stale_request_hours` and the ranking launches elsewhere |
| worker tagged `ready` but `/health` unreachable (SG, peering, nginx) | deleted from LiteLLM (never routed to blindly), counted under `state="ready"`; check peering/SG |
| tick raises unexpectedly | logged with traceback; the loop sleeps and continues (`Restart=always` only matters for a config error at start) |

The hunter never touches an instance or spot request without `glm-role=worker` (or whose
instance is not one of ours), never logs request content (there is none) and redacts
`sk-` tokens from every logged error.

## Tests

```sh
cd ops/fleet/spot-hunter && python3 -m pytest -q     # 25 tests, no network, fake EC2 + fake LiteLLM
```
