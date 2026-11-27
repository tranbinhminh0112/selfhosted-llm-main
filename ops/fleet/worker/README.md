# GLM spot worker — what runs on a worker and how it boots

A worker is a spot GPU instance in some region that serves `glm-5-3-flash`
behind Tokyo's LiteLLM (plan: `~/.claude/plans/do-a-proper-research-hidden-charm.md`).
It adds GPU capacity only. Everything client-facing — the SSM tunnel, keys,
LiteLLM, ClickHouse/MinIO, Grafana — stays on Tokyo.

| | Tokyo (primary) | worker |
|---|---|---|
| ingress | nginx `:8000` → LiteLLM `:4000` | **`worker_nginx` on `<private-ip>:8001`** (drain-aware) |
| engine | `vllm-glm-nvfp4.service` → `vllm_engine_sm120` | `vllm-worker@<profile>.service` → `vllm_engine` |
| KV store | `mooncake_master` (`ops/box/mooncake-master.sh`) | `mooncake_master` (`worker/mooncake-master.sh`, image from the profile) |
| weights | EBS → NVMe by `model-nvme-sync-*.service` | **S3 → NVMe by `bootstrap.sh`** (`s5cmd`) |
| images | built locally (`glm53:sm120-v5`) | pulled from ECR, retagged to the same local name |
| config | hand-installed under `/opt/llmstack` | **`stack/<sha>.tar.gz` from S3**, installed on every boot |
| interruption | n/a (on-demand) | `spot-watcher.service` → `/run/llm/drain` → nginx 503 |
| LiteLLM, DB, Grafana, tunnel | yes | **no** |

Who talks to a worker: only Tokyo, over VPC peering — LiteLLM (`/v1/*`),
the hunter (`/health`), Prometheus (`/metrics`). Security group: TCP 8001 from
`10.0.0.0/16`, nothing else.

## Boot timeline (every boot, not just the first)

`bootstrap.sh` is the launch template's user-data. cloud-init runs user-data
**once per instance**, so its first step installs itself as
`/usr/local/bin/worker-bootstrap.sh` + `worker-bootstrap.service` (oneshot,
enabled), which re-runs it on every later boot. A spot interruption is a
**stop**, and a stop wipes the instance store, so every boot has to be able
to rebuild from S3.

```
t+0      cloud-init / worker-bootstrap.service   tag glm-state=booting
t+0      IMDSv2 tags: glm-role glm-profile glm-artifacts-bucket [glm-stack]
t+0:10   docker up, /opt/dlami/nvme is a mountpoint (never write to / by mistake)
t+0:15   s5cmd (pinned, sha256), stack tarball -> /usr/local/bin, /opt/llmstack, systemd
t+0:20   ECR login + pull (region, else home region ap-northeast-1), retag
t+0:30   s5cmd sync s3://<bucket>/checkpoints/<CHECKPOINT>/* -> NVMe   (skipped if the
         download-complete marker + config.json + model.safetensors.index.json exist)
         ~190 GB NVFP4 / ~350 GB FP8: minutes, bounded by the NIC
t+?      exclude-mtp-layer.py (NVFP4 only), /run/llm/checkpoint-<profile>.ready
         rendered unit -> /opt/llmstack/rendered/, preflight --mode headers
         mooncake_master, worker_nginx, spot-watcher, vllm-worker@<profile>
t+?+9m   /health 200 through nginx -> preflight (full, informational) -> tag glm-state=ready
         (30 min budget; otherwise glm-state=failed:<step> and the hunter stops the box)
```

Logs: `journalctl -t worker-bootstrap` (or `-u worker-bootstrap.service`) and
`/var/log/worker-bootstrap.log`. `bootstrap.sh --dry-run` prints every mutating
command; off-box, `GLM_PROFILE=hopper-fp8-tp8 ./bootstrap.sh --dry-run`
renders a profile from the repo with placeholder identity.

## Profiles (`profiles/<name>.env`)

One file per (instance type, checkpoint, TP). It is read by **two parsers** —
systemd `EnvironmentFile=` in the unit and bash `source` in bootstrap — so it
uses only their common subset: full-line comments, no `${VAR}` references,
double quotes around values with spaces, `\"` for a literal quote inside them.

| profile | instance | image (ECR repo:tag → local) | checkpoint | notes |
|---|---|---|---|---|
| `sm120-nvfp4-tp4` | g7e.24xlarge, 4× RTX PRO 6000 | `glm53-sm120:v5` → `glm53:sm120-v5` | `glm-5-3-flash-nvfp4` | **Tokyo's production unit verbatim**: marlin + EP, KV pinned 28 GiB, 32 seqs, 9728 batched, long-prefill 2304, both patches, `preflight` gates the start |
| `hopper-fp8-tp8` | p5.48xlarge, 8× H100 | `glm53-hopper:glm53-flash` (base image) → `glm53:hopper` | `glm-5-3-flash-fp8` | **first-boot guesses**: no `--kv-cache-memory` (profiler sizes it, then pin), no `--moe-backend` (auto = DeepGEMM), `--block-size 2304` must be re-verified for the native Hopper sparse backend, 64 seqs / 16384 batched unmeasured, `scheduler.py` patch only, preflight logged but not gating (it hard-codes NVFP4 facts) |

Variables: `ECR_IMAGE` (repo:tag; bootstrap prefixes `ECR_REGISTRY` =
`<account>.dkr.ecr.<region>.amazonaws.com`), `LOCAL_IMAGE`, `MOONCAKE_IMAGE`,
`MOONCAKE_SEGMENT_SIZE` (× TP = DRAM store size; 128gb → 512 GB on g7e,
1 TB on p5), `CHECKPOINT` (S3 prefix and NVMe dir), `MODEL_DIR_CONTAINER`,
`TP`, `EXCLUDE_MTP_LAYER`, `PREFLIGHT_GATE`, `VLLM_EXTRA_ENV` (`-e` flags),
`PATCH_MOUNTS` (`-v` flags), `VLLM_ARGS` (everything after the model path).

### ExecStart expansion (why the unit can be a template)

`vllm-worker@.service` puts `$VLLM_EXTRA_ENV $PATCH_MOUNTS ... $VLLM_ARGS`
**unquoted** in `ExecStart=`. Per systemd.service, an unquoted `$VAR` is split
into words at whitespace *honouring quotes inside the value and removing
them*; `${VAR}` is never split. Proved on systemd 257 with an `EnvironmentFile`
holding the real `VLLM_ARGS` (multi-line, JSON in single quotes) and
`ExecStart=/usr/bin/printf '<%s>\n' $VLLM_ARGS`:

```
<--speculative-config>
<{"method":"mtp","num_speculative_tokens":4}>
<--kv-transfer-config>
<{"kv_connector":"MooncakeStoreConnector","kv_role":"kv_both","kv_load_failure_policy":"recompute"}>
```

Each JSON argument is one argv entry, quotes gone — exactly what the Tokyo
unit passes. No per-profile wrapper script is needed. `bootstrap.sh` still
writes `/opt/llmstack/rendered/vllm-worker@<profile>.service`, the
ExecStart with every variable expanded, because `preflight.py --unit` parses
the unit text (it cannot see systemd's expansion) and because a human
debugging a worker should see one command, not three files.

## Drain / undrain by hand

```bash
sudo touch /run/llm/drain     # nginx answers 503 {"error":{"message":"draining",...}} to every
                                  # NEW request on /; /health and /metrics keep passing through.
                                  # LiteLLM cools the deployment on the first 503 and retries elsewhere.
sudo rm /run/llm/drain        # back in service after LiteLLM's cooldown (300 s)
journalctl -u spot-watcher -f # the watcher logs the notice once and never re-touches the flag,
                                  # so a manual rm is not fought.
```

In-flight streams are not cut by the drain; they end when the instance stops
and LiteLLM retries them. The watcher also logs (but does not act on) the
rebalance recommendation.

## Shipping a stack change

1. Edit under `ops/box/` or `ops/fleet/worker/`; `make -C ops/fleet lint`.
2. `make -C ops/fleet stack-tarball` → `ops/fleet/dist/stack-<sha>.tar.gz`
   (`-dirty` if uncommitted; commit first for a real release).
3. `AWS_PROFILE=<owner> make -C ops/fleet stack-upload` → `stack/stack-<sha>.tar.gz`
   **and** `stack/latest.tar.gz`.
4. Workers install it on their **next boot**: the hunter can `stop`/`start` a
   worker to roll it (drain first). A running worker never restarts its engine
   on a re-run of bootstrap. To pin a worker to a version, set its `glm-stack`
   tag to `stack/stack-<sha>.tar.gz`. Roll back by copying an old `<sha>` over
   `latest`.

The tarball also carries `bootstrap.sh` (as `bin/worker-bootstrap.sh`), so a
bootstrap fix ships the same way; the copy in the launch template only ever
runs the first boot of a new instance.

`s5cmd`: upload `s5cmd_2.3.0_Linux-64bit.tar.gz` to `s3://<bucket>/tools/`
once and no boot depends on GitHub (both sources are sha256-checked).

## Adding a profile

1. `profiles/<name>.env` — copy the closest one; every non-obvious flag gets a
   comment line above it. Keep it parseable by both systemd and bash (above).
2. ECR: push the image the profile names; S3: `checkpoints/<CHECKPOINT>/`
   (`config.json` + `model.safetensors.index.json` + shards; for NVFP4 run
   `exclude-mtp-layer.py` on the copy before uploading).
3. Terraform: a launch template with `glm-profile=<name>`, and a `types:` entry
   in the hunter's `fleet.yaml`.
4. If `preflight.py` does not know the checkpoint, set `PREFLIGHT_GATE=0`
   until it does — it still runs and is logged.
5. `make lint stack-tarball stack-upload`; launch one by hand; run the
   checklist below.

## Metrics-only guarantees on a worker

- `nginx-worker.conf`: `access_log off`, `error_log` at `warn`; strips the same
  redaction-bypass headers as Tokyo's nginx (only Tokyo can reach a worker
  anyway).
- `spot-watcher.sh`: journal lines contain the action, its time and the
  instance-id, never a request.
- `bootstrap.sh`: handles no requests; logs commands, paths, sizes, states.
- vLLM's container log is the same as on Tokyo (`--log-opt max-size=50m`);
  `/metrics` is what Prometheus scrapes, over peering, through nginx.
- No LiteLLM, no ClickHouse, no MinIO on a worker: nothing to write prompts into.

## Verify a fresh worker

From the owner's laptop (region of the worker):

```bash
aws ec2 describe-instances --filters Name=tag:glm-role,Values=worker \
  --query 'Reservations[].Instances[].[InstanceId,PrivateIpAddress,State.Name,Tags[?Key==`glm-state`].Value|[0],Tags[?Key==`glm-stack-version`].Value|[0]]' --output table
```

- [ ] `glm-state=ready` within 30 min of launch (`booting` → `ready`; `failed:<step>` names the step — `journalctl -t worker-bootstrap` on the box via SSM).
- [ ] On the box (SSM shell): `systemctl status vllm-worker@<profile> spot-watcher worker-bootstrap`;
      `docker ps` shows `vllm_engine`, `mooncake_master`, `worker_nginx`.
- [ ] `python3 /usr/local/bin/preflight.py --unit /opt/llmstack/rendered/vllm-worker@<profile>.service`
      exits 0 (sm120). For hopper, read the FAILs: they should all be the NVFP4-only facts.
- [ ] From Tokyo (`llm.rs`): `curl -s http://<private-ip>:8001/health -o /dev/null -w '%{http_code}\n'` → `200`
      over peering; `curl -s http://<private-ip>:8001/metrics | grep -c '^vllm:'` → non-zero.
- [ ] `curl -s http://<private-ip>:8001/nginx-health` → `ok`; drain test: `touch /run/llm/drain`
      on the worker → `curl -s http://<private-ip>:8001/v1/models` from Tokyo → 503 JSON, `/health` still 200; `rm` → 200.
- [ ] `journalctl -u vllm-worker@<profile> | grep -E "MoE backend|GPU KV cache size"` — backend and KV
      tokens match the profile's expectations (sm120: marlin, ~4.2M tokens; hopper: record the numbers, then pin).
- [ ] Prometheus target (hunter-written `workers.json`) shows the box with its `box=` label and the
      Grafana `box` variable lists it.

Owner-side prerequisites this README assumes exist: bucket
`vd-glm-artifacts` (`checkpoints/`, `stack/`, `tools/`), ECR repos
`glm53-sm120` and `glm53-hopper` (+ replication), the `glm-worker` instance
role, the launch templates with **instance metadata tags enabled**, peering.
