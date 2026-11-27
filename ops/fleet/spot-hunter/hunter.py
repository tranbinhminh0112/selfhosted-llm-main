#!/usr/bin/env python3
"""spot-hunter -- keep N spot GPU workers registered behind the Tokyo LiteLLM.

One tick, in order (see README.md):
  a. inventory   describe-instances (tag glm-role=worker) + our spot requests, every region
  b. reconcile   LiteLLM deployments == {ready + running + /health 200 workers};
                 503 (draining) or ec2 `stopping` -> /model/block; gone -> /model/delete
  c. budget      spend = sum(latest spot price of running workers); under budget and
                 under max_workers -> rank (region, AZ, type) by placement score, then
                 capacity_units/price, then region_priority -> run-instances the top one
  d. hygiene     booting > boot_timeout_min -> stop + tag failed:boot-timeout;
                 request whose instance sat stopped > stale_request_hours -> cancel + terminate
  e. outputs     prometheus file_sd targets (workers.json) + hunter.prom + :9105 /metrics

Deps: python3 >= 3.10, boto3, PyYAML. Everything else is stdlib.
METRICS-ONLY POLICY: this program never sees request content; it must never log a
LiteLLM response verbatim either (they can carry keys) -- see _redact().
"""
from __future__ import annotations

import argparse
import dataclasses
import datetime as dt
import http.server
import json
import logging
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.request

try:
    import boto3  # only needed for real ticks; tests inject fakes
except ImportError:  # pragma: no cover
    boto3 = None

log = logging.getLogger("hunter")

# Default model groups, used only to migrate a legacy `types:` config. A profile
# now names its own groups, because the fleet serves more than one model: a
# hopper-deepseek-v41-tp8 worker must register into deepseek-v41-flash, not into
# glm-5-3-flash, or the team's GLM requests would be routed to DeepSeek.
MODEL_GROUP = "deepseek-v41-flash"
# None since 2026-09-16: GLM's fast lane was a low-reasoning-effort variant of the
# same engine (extra_body chat_template_kwargs). DeepSeek-V4.1-Flash has no tested
# equivalent, so the fleet serves one group per profile until one exists.
FAST_GROUP = None
WORKER_PORT = 8001
HEALTH_TIMEOUT_S = 3
# Deployment ids we own: <instance-id> and <instance-id>-fast. The Tokyo primary keeps
# `glm-primary` / `glm-primary-fast` in YAML and is never touched.
OWNED_ID = re.compile(r"^(i-[0-9a-f]{8,17})(-fast)?$")
_KEY_RE = re.compile(r"sk-[A-Za-z0-9_\-]+")

DEFAULTS = {
    "budget_usd_per_hour": 0.0,
    "max_workers": 0,
    "regions": [],
    "region_priority": [],
    "profiles": {},
    "types": {},          # legacy, keyed by instance type; migrated in load_config
    "litellm_url": "http://127.0.0.1:4000",
    "litellm_config": "/opt/llmstack/litellm-config.yaml",
    "boot_timeout_min": 30,
    "stale_request_hours": 6,
    "interval_seconds": 300,
    "targets_dir": "/opt/llmstack/prometheus-targets",
}


def _redact(s) -> str:
    return _KEY_RE.sub("sk-REDACTED", str(s))


def utcnow() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


# ----------------------------------------------------------------------------- config
def load_config(path: str) -> dict:
    import yaml

    with open(path) as f:
        cfg = {**DEFAULTS, **(yaml.safe_load(f) or {})}
    if not cfg["region_priority"]:
        cfg["region_priority"] = list(cfg["regions"])

    # Legacy `types:` was keyed by INSTANCE TYPE, which made p5.48xlarge resolve to
    # exactly one profile -- GLM or DeepSeek, never both. Migrate it rather than
    # break a hub whose /opt/llmstack/fleet.yaml has not been updated yet.
    if cfg["types"] and not cfg["profiles"]:
        log.warning("config: `types:` is deprecated (one profile per instance type); "
                    "migrating to `profiles:`. Update fleet.yaml -- see fleet.example.yaml")
        migrated = {}
        for itype, t in cfg["types"].items():
            if "profile" not in t:
                raise SystemExit(f"config: types.{itype}.profile missing")
            migrated[t["profile"]] = {**{k: v for k, v in t.items() if k != "profile"},
                                      "instance_type": itype,
                                      "model_group": MODEL_GROUP, "fast_group": FAST_GROUP}
            # a legacy config predates multi-model; it migrates onto whatever the
            # fleet serves TODAY, not onto the group that was live when it was written
        cfg["profiles"] = migrated
    elif cfg["types"] and cfg["profiles"]:
        raise SystemExit("config: set either `profiles:` or the legacy `types:`, not both")

    for name, p in cfg["profiles"].items():
        for k in ("instance_type", "capacity_units", "max_price", "max_parallel_requests", "model_group"):
            if k not in p:
                raise SystemExit(f"config: profiles.{name}.{k} missing")
        # template_group: which litellm-config.yaml deployment supplies the shape
        # (provider prefix, pricing, rpm, supported_endpoints). Defaults to the
        # group itself; a model with no entry of its own (DeepSeek) borrows GLM's
        # and has litellm_params.model rewritten to its own group.
        p.setdefault("template_group", p["model_group"])
        p.setdefault("fast_group", None)
    return cfg


def instance_types(cfg: dict) -> list[str]:
    """Deduped instance types across profiles. Deduping is not cosmetic:
    get_spot_placement_scores is capped at 10 distinct configurations per 24 h and
    placement_scores() makes ONE call PER TYPE, so two p5 profiles asking twice
    would burn the quota twice as fast for identical answers."""
    return sorted({p["instance_type"] for p in cfg["profiles"].values()})


def all_groups(cfg: dict) -> set[str]:
    """Every LiteLLM model group the fleet owns deployments in."""
    out = set()
    for p in cfg["profiles"].values():
        out.add(p["model_group"])
        if p.get("fast_group"):
            out.add(p["fast_group"])
    return out


def load_infra(path: str) -> dict:
    """Terraform output. Missing/invalid => {} and the tick refuses to launch (never guesses subnets)."""
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        log.warning("infra file %s missing: launches disabled this tick", path)
        return {}
    except ValueError as e:
        log.error("infra file %s unreadable (%s): launches disabled this tick", path, e)
        return {}


def load_template(path: str, groups=None) -> dict:
    """The Tokyo deployments from litellm-config.yaml are the template for every worker:
    same provider prefix, pricing (in BOTH litellm_params and model_info -- see the comments
    in that file), supported_endpoints, extra_body for the fast lane. Only api_base and
    max_parallel_requests are per worker."""
    import yaml

    with open(path) as f:
        doc = yaml.safe_load(f) or {}
    groups = set(groups) if groups else ({MODEL_GROUP} | ({FAST_GROUP} if FAST_GROUP else set()))
    out = {}
    for entry in doc.get("model_list", []):
        name = entry.get("model_name")
        if name in groups and name not in out:
            info = dict(entry.get("model_info") or {})
            # TEMPLATE-ONLY FIELDS, stripped so they cannot reach a worker.
            #
            # `blocked` is the important one. The hub entry has to STAY in
            # litellm-config.yaml -- this function is the only source of the
            # deployment shape, and it SystemExits below without it -- but once
            # real workers are registered through /model/new that entry should
            # no longer take traffic. Marking it `blocked: true` achieves that.
            # Copying the flag into every worker would then silently block the
            # entire fleet: they would appear registered and receive nothing.
            #
            # `id` is stripped for the same reason -- worker_deployments sets its
            # own, but a template id leaking through would collide.
            for k in ("blocked", "id", "db_model"):
                info.pop(k, None)
            out[name] = {
                "litellm_params": dict(entry.get("litellm_params") or {}),
                "model_info": info,
            }
    missing = sorted(groups - set(out))
    if missing:
        raise SystemExit(f"{path}: no template deployment for {missing}")
    return out


# --------------------------------------------------------------------------- inventory
@dataclasses.dataclass
class Worker:
    id: str
    region: str
    az: str
    type: str
    ec2_state: str            # pending|running|stopping|stopped|shutting-down|terminated
    private_ip: str | None
    profile: str | None
    glm_state: str | None     # booting|ready|failed:<reason>|None (bootstrap has not tagged yet)
    launch_time: dt.datetime | None
    spot_request_id: str | None
    state_since: dt.datetime | None = None   # parsed from StateTransitionReason, if any
    health: int | None = None                # HTTP status of GET /health, None = unreachable

    @property
    def serving(self) -> bool:
        return self.ec2_state == "running" and self.glm_state == "ready" and self.health == 200

    @property
    def draining(self) -> bool:
        return self.ec2_state == "stopping" or (self.ec2_state == "running" and self.health == 503)

    @property
    def alive(self) -> bool:  # counts toward max_workers and spend
        return self.ec2_state in ("pending", "running")


@dataclasses.dataclass
class SpotRequest:
    id: str
    region: str
    state: str
    instance_id: str | None
    update_time: dt.datetime | None


_REASON_TS = re.compile(r"\((\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) GMT\)")


def _reason_time(reason: str | None) -> dt.datetime | None:
    m = _REASON_TS.search(reason or "")
    if not m:
        return None
    return dt.datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S").replace(tzinfo=dt.timezone.utc)


def _tags(obj) -> dict:
    return {t["Key"]: t["Value"] for t in obj.get("Tags", [])}


def inventory(ec2_for, regions) -> tuple[list[Worker], list[SpotRequest]]:
    workers, requests = [], []
    for region in regions:
        ec2 = ec2_for(region)
        pages = ec2.get_paginator("describe_instances").paginate(
            Filters=[{"Name": "tag:glm-role", "Values": ["worker"]},
                     {"Name": "tag-key", "Values": ["glm-fleet"]}])
        for page in pages:
            for res in page.get("Reservations", []):
                for inst in res.get("Instances", []):
                    tags = _tags(inst)
                    workers.append(Worker(
                        id=inst["InstanceId"], region=region,
                        az=inst.get("Placement", {}).get("AvailabilityZone", ""),
                        type=inst.get("InstanceType", ""),
                        ec2_state=inst.get("State", {}).get("Name", "unknown"),
                        private_ip=inst.get("PrivateIpAddress"),
                        profile=tags.get("glm-profile"), glm_state=tags.get("glm-state"),
                        launch_time=inst.get("LaunchTime"),
                        spot_request_id=inst.get("SpotInstanceRequestId"),
                        state_since=_reason_time(inst.get("StateTransitionReason")),
                    ))
        ours = {w.id for w in workers if w.region == region}
        pages = ec2.get_paginator("describe_spot_instance_requests").paginate(
            Filters=[{"Name": "state", "Values": ["open", "active", "disabled"]}])
        for page in pages:
            for r in page.get("SpotInstanceRequests", []):
                tags = _tags(r)
                if tags.get("glm-role") != "worker" and r.get("InstanceId") not in ours:
                    continue  # never touch requests that are not ours
                requests.append(SpotRequest(
                    id=r["SpotInstanceRequestId"], region=region, state=r.get("State", ""),
                    instance_id=r.get("InstanceId"),
                    update_time=(r.get("Status") or {}).get("UpdateTime")))
    return workers, requests


def probe_health(ip: str, timeout: float = HEALTH_TIMEOUT_S) -> int | None:
    """GET http://<ip>:8001/health through the worker nginx; 200 = serving, 503 = draining."""
    try:
        with urllib.request.urlopen(f"http://{ip}:{WORKER_PORT}/health", timeout=timeout) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except (urllib.error.URLError, OSError, TimeoutError):
        return None


# ----------------------------------------------------------------------------- litellm
class LiteLLM:
    """Thin client for the 1.100.0 management endpoints (schemas read from the installed
    package on the box, 2026-09-12 -- see README 'LiteLLM endpoints'):
      POST /model/new     body Deployment{model_name, litellm_params, model_info{id,...}}
      POST /model/delete  body ModelInfoDelete{id}
      POST /model/block   body BlockModelRequest{model_id}   -> LiteLLM_ProxyModelTable.blocked=True,
      POST /model/unblock body BlockModelRequest{model_id}      router._filter_blocked_deployments skips it
      GET  /model/info    -> {"data": [{model_name, litellm_params, model_info{id, db_model, blocked}}]}
    """

    def __init__(self, url: str, key: str | None, timeout: float = 15):
        self.url, self.key, self.timeout = url.rstrip("/"), key, timeout

    def _call(self, method: str, path: str, body: dict | None = None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.url + path, data=data, method=method,
                                     headers={"Authorization": f"Bearer {self.key}",
                                              "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                return json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            detail = e.read(300).decode(errors="replace")
            raise RuntimeError(f"{method} {path} -> {e.code}: {_redact(detail)}") from None

    def list(self) -> list[dict]:
        return self._call("GET", "/model/info").get("data", [])

    def add(self, deployment: dict):
        return self._call("POST", "/model/new", deployment)

    def delete(self, id_: str):
        return self._call("POST", "/model/delete", {"id": id_})

    def block(self, id_: str):
        return self._call("POST", "/model/block", {"model_id": id_})

    def unblock(self, id_: str):
        return self._call("POST", "/model/unblock", {"model_id": id_})


def cooldown_for(fleet_size: int) -> int:
    """300 s when there is somewhere else to route, 10 s when there is not.

    A cooldown is a way of saying "route elsewhere". With a single deployment
    there is no elsewhere, so a long one does not protect anything -- it converts
    a recovering engine into a blackout. Measured on 2026-09-17: the engine was
    down 7 minutes, the endpoint 12.6, because every request during the weight
    load hit a 502 and re-armed a 300 s cooldown.

    This used to be hardcoded to 300, which is right for the fleet this hunter
    was designed for and wrong for the single worker it would actually meet on
    its first run.
    """
    return 300 if fleet_size > 1 else 10


def worker_deployments(w: Worker, template: dict, profiles: dict,
                       fleet_size: int = 1) -> dict[str, dict]:
    """Every LiteLLM entry for one worker, keyed by deployment id. Which model group
    those land in comes from the worker's OWN profile tag, not from its instance type:
    a p5 may be running GLM or DeepSeek and only the tag says which."""
    prof = profiles.get(w.profile or "", {})
    if not prof:
        log.warning("worker %s has profile %r with no entry in profiles: not registering",
                    w.id, w.profile)
        return {}
    groups = [(prof["model_group"], "")]
    if prof.get("fast_group"):
        groups.append((prof["fast_group"], "-fast"))
    tmpl = template[prof["template_group"]]
    out = {}
    for group, suffix in groups:
        t = template.get(group, tmpl)
        params = dict(t["litellm_params"])
        params["api_base"] = f"http://{w.private_ip}:{WORKER_PORT}/v1"
        # Borrowed template: rewrite the model id to this profile's own group,
        # keeping the provider prefix (hosted_vllm/...). Without this a DeepSeek
        # worker would ask vLLM for "glm-5-3-flash" and 404 on every request.
        if group not in template:
            m = str(params.get("model", ""))
            params["model"] = f"{m.split('/', 1)[0]}/{group}" if "/" in m else group
        params.update(prof.get("litellm_params_overrides") or {})
        if suffix == "":
            params["max_parallel_requests"] = prof.get("max_parallel_requests", params.get("max_parallel_requests"))
        # fast lane keeps the Tokyo fast-lane value verbatim: it shares the worker's slots
        # exactly as Tokyo's does, so the ratio (4 of 32) is the tested one.
        info = dict(t["model_info"])
        info.update({
            "id": f"{w.id}{suffix}",
            "cooldown_time": cooldown_for(fleet_size),
            "allowed_fails_policy": {"InternalServerErrorAllowedFails": 0},
            "box": w.id, "region": w.region, "az": w.az,
            "profile": w.profile, "instance_type": w.type, "model_group": group,
        })
        out[info["id"]] = {"model_name": group, "litellm_params": params, "model_info": info}
    return out


def plan_reconcile(workers: list[Worker], current: list[dict], template: dict, profiles: dict) -> list[tuple]:
    """Pure decision: returns [(action, id, payload|None)], action in add|delete|block|unblock."""
    desired: dict[str, dict] = {}
    blockable: set[str] = set()
    for w in workers:
        if w.serving and w.private_ip:
            desired.update(worker_deployments(w, template, profiles, fleet_size=len(workers)))
        elif w.draining:
            blockable.update({w.id, f"{w.id}-fast"})
    present = {}
    for d in current:
        id_ = (d.get("model_info") or {}).get("id") or ""
        groups = {p["model_group"] for p in profiles.values()} | \
                 {p["fast_group"] for p in profiles.values() if p.get("fast_group")}
        if OWNED_ID.match(id_) and d.get("model_name") in groups:
            present[id_] = bool((d.get("model_info") or {}).get("blocked"))
    actions = []
    for id_, blocked in sorted(present.items()):
        if id_ in desired:
            if blocked:
                actions.append(("unblock", id_, None))
        elif id_ in blockable:
            if not blocked:
                actions.append(("block", id_, None))
        else:
            actions.append(("delete", id_, None))
    for id_, dep in sorted(desired.items()):
        if id_ not in present:
            actions.append(("add", id_, dep))
    # a worker that vanished from every region but still has a deployment falls through the
    # first loop as neither desired nor blockable -> delete.
    return actions


GONE_STATES = frozenset({"terminated", "shutting-down", "not-found"})


def confirm_deletes(actions: list[tuple], current: list[dict], known_ids: set[str],
                    lookup) -> list[tuple]:
    """Keep a delete only when the instance behind it is confirmed gone.

    plan_reconcile deletes every hunter-shaped deployment (OWNED_ID) whose
    instance is absent from this tick's inventory. But inventory is narrow on
    purpose -- configured regions only, and only instances tagged glm-fleet -- so
    "absent from inventory" means "not visible to me", not "gone".

    That difference is the whole endpoint. On 2026-09-23 the live worker was
    registered under its instance id (i-0243e2350f50a670a, us-east-2, no
    glm-fleet tag) and the YAML entry was marked blocked. The first tick with EC2
    rights would have deleted the team's only routable deployment, and deleted
    every re-registration again on the next tick.

    `lookup(region, instance_id)` returns the EC2 state name, "not-found", or
    None when the lookup failed. A delete survives only when the instance is
    terminated, shutting down, or not found IN THE REGION THE DEPLOYMENT RECORDS.
    Everything else keeps the deployment, including a failed lookup and a
    deployment with no recorded region: a stale deployment costs one cooldown,
    a wrongly deleted one takes the endpoint down.

    Deletes for instances the hunter DID inventory are not re-checked -- its own
    view of those is current, and a terminated worker it can see is exactly
    what plan_reconcile is meant to clean up.
    """
    by_id = {(d.get("model_info") or {}).get("id"): d for d in current}
    kept = []
    for action, id_, payload in actions:
        if action != "delete":
            kept.append((action, id_, payload))
            continue
        box = id_[:-len("-fast")] if id_.endswith("-fast") else id_
        if box in known_ids:
            kept.append((action, id_, payload))
            continue
        region = ((by_id.get(id_) or {}).get("model_info") or {}).get("region")
        if not region:
            log.warning("reconcile: NOT deleting %s -- outside my inventory and it records no "
                        "region, so I cannot confirm %s is gone", id_, box)
            continue
        state = lookup(region, box)
        if state in GONE_STATES:
            kept.append((action, id_, payload))
        else:
            log.warning("reconcile: NOT deleting %s -- %s in %s is %s, outside my inventory "
                        "(region list or glm-fleet tag), so it is not mine to remove",
                        id_, box, region, state or "unknown (lookup failed)")
    return kept


def ec2_state_lookup(ec2_for):
    """lookup(region, instance_id) for confirm_deletes, backed by DescribeInstances."""
    def lookup(region: str, instance_id: str) -> str | None:
        try:
            resp = ec2_for(region).describe_instances(InstanceIds=[instance_id])
        except Exception as e:
            code = ((getattr(e, "response", None) or {}).get("Error") or {}).get("Code", "")
            if code == "InvalidInstanceID.NotFound":
                return "not-found"
            log.error("describe %s in %s failed: %s", instance_id, region, e)
            return None
        for res in resp.get("Reservations", []):
            for inst in res.get("Instances", []):
                return (inst.get("State") or {}).get("Name", "unknown")
        return "not-found"
    return lookup


def apply_reconcile(ll: LiteLLM, actions: list[tuple], dry_run: bool) -> int:
    ok = 0
    for action, id_, payload in actions:
        if dry_run:
            log.info("dry-run: would %s deployment %s", action, id_)
            continue
        try:
            {"add": lambda: ll.add(payload), "delete": lambda: ll.delete(id_),
             "block": lambda: ll.block(id_), "unblock": lambda: ll.unblock(id_)}[action]()
            log.info("litellm: %s %s", action, id_)
            ok += 1
        except Exception as e:  # LiteLLM down/refusing: log, keep going, next tick retries
            log.error("litellm: %s %s failed: %s", action, id_, _redact(e))
    return ok


# ------------------------------------------------------------------------- spot market
def spot_prices(ec2_for, regions, types) -> dict[tuple[str, str, str], float]:
    """Latest Linux/UNIX spot price per (region, az, type)."""
    out: dict[tuple[str, str, str], float] = {}
    for region in regions:
        try:
            pages = ec2_for(region).get_paginator("describe_spot_price_history").paginate(
                InstanceTypes=list(types), ProductDescriptions=["Linux/UNIX"], StartTime=utcnow())
            for page in pages:
                for p in page.get("SpotPriceHistory", []):
                    out.setdefault((region, p["AvailabilityZone"], p["InstanceType"]), float(p["SpotPrice"]))
        except Exception as e:
            log.warning("%s: describe_spot_price_history failed: %s", region, e)
    return out


def placement_scores(ec2_for, regions, types, home_region) -> dict[tuple[str, str, str], int]:
    """(region, az-name, type) -> 1..10. One call PER TYPE with all regions: the API is capped
    at 10 distinct configurations per 24 h and a configuration is the (types, capacity) tuple,
    so two stable configurations are safe; one per region x type could be 12. The response
    carries AZ *ids* (apne1-az4), mapped to names with describe_availability_zones."""
    out: dict[tuple[str, str, str], int] = {}
    az_names: dict[tuple[str, str], str] = {}
    for region in regions:
        try:
            for z in ec2_for(region).describe_availability_zones().get("AvailabilityZones", []):
                az_names[(region, z["ZoneId"])] = z["ZoneName"]
        except Exception as e:
            log.warning("%s: describe_availability_zones failed: %s", region, e)
    ec2 = ec2_for(home_region)
    for itype in types:
        token = None
        try:
            while True:
                kw = dict(InstanceTypes=[itype], TargetCapacity=1, SingleAvailabilityZone=True,
                          RegionNames=list(regions), MaxResults=100)
                if token:
                    kw["NextToken"] = token
                resp = ec2.get_spot_placement_scores(**kw)
                for s in resp.get("SpotPlacementScores", []):
                    name = az_names.get((s["Region"], s.get("AvailabilityZoneId", "")))
                    if name:
                        out[(s["Region"], name, itype)] = int(s["Score"])
                token = resp.get("NextToken")
                if not token:
                    break
        except Exception as e:
            log.warning("get_spot_placement_scores(%s) failed: %s", itype, e)
    return out


@dataclasses.dataclass
class Candidate:
    region: str
    az: str
    type: str
    profile: str
    score: int
    price: float | None    # None = no spot price returned for this pool
    units: float
    subnet: str | None
    launch_template: str | None
    reason: str = ""      # why it was dropped; "" = eligible

    @property
    def eligible(self) -> bool:
        return self.reason == ""


def rank(scores, prices, cfg, infra, spend: float) -> list[Candidate]:
    """All scored pools, best first; ineligible ones keep a reason so --dry-run can show them."""
    budget = float(cfg["budget_usd_per_hour"])
    prio = {r: i for i, r in enumerate(cfg["region_priority"])}
    cands = []
    # One candidate per (pool, PROFILE). Two profiles on the same instance type share
    # a placement score and a spot price but have their own launch template, capacity
    # units and price cap, so they rank independently.
    for (region, az, itype), score in scores.items():
        for pname, prof in cfg["profiles"].items():
            if prof["instance_type"] != itype:
                continue
            price = prices.get((region, az, itype))
            r = infra.get(region) or {}
            subnet = (r.get("subnets_by_az") or {}).get(az)
            lt = ((r.get("launch_templates") or {}).get(pname) or {}).get("id")
            c = Candidate(region, az, itype, pname, score, price, float(prof["capacity_units"]), subnet, lt)
            if not subnet or not lt:
                c.reason = "no-infra"
            elif price is None:
                c.reason = "no-price"
            elif price > float(prof["max_price"]):
                c.reason = "over-max-price"
            elif spend + price > budget:
                c.reason = "over-budget"
            cands.append(c)

    def key(c: Candidate):
        upp = c.units / c.price if c.price else 0.0
        return (c.eligible, c.score, upp, -prio.get(c.region, len(prio)))

    return sorted(cands, key=key, reverse=True)


def launch_request(c: Candidate, now: dt.datetime) -> dict:
    """The exact run_instances kwargs. The launch template carries the AMI, profile tags,
    user-data and the persistent/stop spot options; here only placement + provenance.
    glm-state=booting is seeded so boot-timeout hygiene works even if the bootstrap never
    runs far enough to tag itself."""
    tags = [{"Key": "glm-launched-by", "Value": "hunter"},
            {"Key": "glm-launched-at", "Value": now.strftime("%Y-%m-%dT%H:%M:%SZ")}]
    return dict(
        LaunchTemplate={"LaunchTemplateId": c.launch_template},
        SubnetId=c.subnet, MinCount=1, MaxCount=1,
        TagSpecifications=[
            {"ResourceType": "instance", "Tags": tags + [{"Key": "glm-state", "Value": "booting"}]},
            {"ResourceType": "spot-instances-request", "Tags": tags},
        ])


# ------------------------------------------------------------------------------ hygiene
def plan_hygiene(workers: list[Worker], requests: list[SpotRequest], cfg, now: dt.datetime) -> list[tuple]:
    """[(action, region, id, reason)] with action in stop|cancel|terminate."""
    acts = []
    boot_limit = dt.timedelta(minutes=float(cfg["boot_timeout_min"]))
    stale = dt.timedelta(hours=float(cfg["stale_request_hours"]))
    by_id = {w.id: w for w in workers}
    for w in workers:
        if w.ec2_state != "running":
            continue
        booting = w.glm_state in (None, "booting")
        if booting and w.launch_time and now - w.launch_time > boot_limit:
            acts.append(("stop", w.region, w.id, "boot-timeout"))
        elif w.glm_state and w.glm_state.startswith("failed:"):
            # a failed worker burns its spot price for nothing; stop it (EBS kept for debugging),
            # the stale-request rule terminates it later.
            acts.append(("stop", w.region, w.id, w.glm_state))
    for r in requests:
        w = by_id.get(r.instance_id or "")
        if w is None or w.ec2_state != "stopped":
            continue
        since = w.state_since or r.update_time
        if since and now - since > stale:
            acts.append(("cancel", r.region, r.id, "stale-request"))
            acts.append(("terminate", r.region, w.id, "stale-request"))
    return acts


def apply_hygiene(ec2_for, acts: list[tuple], dry_run: bool) -> None:
    for action, region, id_, reason in acts:
        if dry_run:
            log.info("dry-run: would %s %s in %s (%s)", action, id_, region, reason)
            continue
        ec2 = ec2_for(region)
        try:
            if action == "stop":
                ec2.create_tags(Resources=[id_], Tags=[{"Key": "glm-state", "Value": f"failed:{reason}"}])
                ec2.stop_instances(InstanceIds=[id_])
            elif action == "cancel":
                ec2.cancel_spot_instance_requests(SpotInstanceRequestIds=[id_])
            elif action == "terminate":
                ec2.terminate_instances(InstanceIds=[id_])
            log.warning("hygiene: %s %s in %s (%s)", action, id_, region, reason)
        except Exception as e:
            log.error("hygiene: %s %s in %s failed: %s", action, id_, region, e)


# ------------------------------------------------------------------------------ outputs
def _atomic_write(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def file_sd(workers: list[Worker]) -> list[dict]:
    """Prometheus file_sd: every running worker with a private IP (booting ones show as
    up=0 until vLLM answers, which is the useful signal)."""
    return [{"targets": [f"{w.private_ip}:{WORKER_PORT}"],
             "labels": {"box": w.id, "region": w.region, "az": w.az, "type": w.type,
                        "profile": w.profile or ""}}
            for w in sorted(workers, key=lambda w: w.id)
            if w.ec2_state == "running" and w.private_ip]


def _lbl(**kw) -> str:
    return "{" + ",".join(f'{k}="{str(v).replace(chr(34), "")}"' for k, v in kw.items()) + "}"


def metrics_text(workers, cands, prices, spend, cfg, launches, tick_ts, litellm_ok: bool) -> str:
    L = []
    counts: dict[str, int] = {}
    for w in workers:
        if w.serving:
            st = "serving"
        elif w.draining:
            st = "draining"
        elif w.ec2_state != "running":
            st = w.ec2_state                       # a stale glm-state tag on a stopped box is not a state
        else:
            st = (w.glm_state or "untagged").split(":")[0]   # booting | ready(unhealthy) | failed
        counts[st] = counts.get(st, 0) + 1
    L.append("# TYPE glm_fleet_workers gauge")
    for st, n in sorted(counts.items()):
        L.append(f"glm_fleet_workers{_lbl(state=st)} {n}")
    L += ["# TYPE glm_fleet_spend_usd_per_hour gauge", f"glm_fleet_spend_usd_per_hour {spend:.4f}",
          "# TYPE glm_fleet_budget_usd_per_hour gauge",
          f"glm_fleet_budget_usd_per_hour {float(cfg['budget_usd_per_hour']):.4f}",
          "# TYPE glm_fleet_max_workers gauge", f"glm_fleet_max_workers {int(cfg['max_workers'])}",
          "# TYPE glm_fleet_last_tick_timestamp gauge", f"glm_fleet_last_tick_timestamp {tick_ts:.0f}",
          "# TYPE glm_fleet_launches_total counter", f"glm_fleet_launches_total {launches}",
          "# TYPE glm_fleet_litellm_up gauge", f"glm_fleet_litellm_up {int(litellm_ok)}",
          "# TYPE glm_fleet_candidates gauge"]
    for c in cands:
        L.append(f"glm_fleet_candidates{_lbl(region=c.region, az=c.az, type=c.type, eligible=int(c.eligible))} {c.score}")
    L.append("# TYPE glm_fleet_spot_price gauge")
    for (region, az, itype), p in sorted(prices.items()):
        L.append(f"glm_fleet_spot_price{_lbl(region=region, az=az, type=itype)} {p:.4f}")
    return "\n".join(L) + "\n"


class _MetricsHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ("/metrics", "/"):
            self.send_error(404)
            return
        body = self.server.metrics_text.encode()  # type: ignore[attr-defined]
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):  # keep the journal to hunter lines only
        pass


def serve_metrics(bind: str):
    host, _, port = bind.rpartition(":")
    srv = http.server.ThreadingHTTPServer((host or "127.0.0.1", int(port)), _MetricsHandler)
    srv.metrics_text = "# hunter: no tick yet\n"  # type: ignore[attr-defined]
    threading.Thread(target=srv.serve_forever, daemon=True, name="metrics").start()
    log.info("metrics on http://%s:%s/metrics", host or "127.0.0.1", port)
    return srv


# --------------------------------------------------------------------------------- tick
class Hunter:
    def __init__(self, cfg, infra, template, ec2_for, litellm: LiteLLM, health=probe_health):
        self.cfg, self.infra, self.template = cfg, infra, template
        self.ec2_for, self.litellm, self.health = ec2_for, litellm, health
        self.launches = 0
        self.last_metrics = "# hunter: no tick yet\n"

    def tick(self, dry_run=False, rank_only=False) -> dict:
        cfg, now = self.cfg, utcnow()
        profiles = cfg["profiles"]
        itypes = instance_types(cfg)
        # a. inventory
        workers, requests = inventory(self.ec2_for, cfg["regions"])
        for w in workers:
            if w.ec2_state == "running" and w.private_ip and w.glm_state == "ready":
                w.health = self.health(w.private_ip)
        for w in workers:
            log.info("worker %s %s %s %s state=%s glm=%s ip=%s health=%s", w.id, w.region, w.az,
                     w.type, w.ec2_state, w.glm_state, w.private_ip, w.health)
        # b. reconcile
        actions, litellm_ok = [], True
        if not rank_only:
            try:
                current = self.litellm.list()
                actions = plan_reconcile(workers, current, self.template, profiles)
                actions = confirm_deletes(actions, current, {w.id for w in workers},
                                          ec2_state_lookup(self.ec2_for))
                apply_reconcile(self.litellm, actions, dry_run)
            except Exception as e:
                litellm_ok = False
                log.error("litellm unreachable, reconcile skipped this tick: %s", _redact(e))
        # c. budget + ranking
        prices = spot_prices(self.ec2_for, cfg["regions"], itypes)
        spend = sum(prices.get((w.region, w.az, w.type), 0.0) for w in workers if w.alive)
        alive = sum(1 for w in workers if w.alive) + sum(1 for r in requests if r.state == "open" and not r.instance_id)
        budget, max_workers = float(cfg["budget_usd_per_hour"]), int(cfg["max_workers"])
        cands, launch, launched = [], None, None
        want = spend < budget and alive < max_workers
        if want or dry_run or rank_only:
            scores = placement_scores(self.ec2_for, cfg["regions"], itypes, cfg["region_priority"][0] if cfg["region_priority"] else cfg["regions"][0])
            cands = rank(scores, prices, cfg, self.infra, spend)
            top = next((c for c in cands if c.eligible), None)
            if top is not None:
                if not self.infra:
                    log.error("no fleet-infra.json: refusing to launch")
                else:
                    launch = launch_request(top, now)
            if want and launch and not dry_run and not rank_only:
                try:
                    resp = self.ec2_for(top.region).run_instances(**launch)
                    launched = resp["Instances"][0]["InstanceId"]
                    self.launches += 1
                    log.warning("launched %s %s profile=%s in %s/%s score=%d price=%.2f", launched, top.type, top.profile, top.region, top.az, top.score, top.price)
                except Exception as e:
                    log.error("run_instances in %s/%s failed: %s", top.region, top.az, e)
        else:
            log.info("no launch: spend=%.2f/%.2f $/h, workers=%d/%d", spend, budget, alive, max_workers)
        # d. hygiene
        hyg = [] if rank_only else plan_hygiene(workers, requests, cfg, now)
        apply_hygiene(self.ec2_for, hyg, dry_run)
        # e. outputs
        self.last_metrics = metrics_text(workers, cands, prices, spend, cfg, self.launches, now.timestamp(), litellm_ok)
        if not (dry_run or rank_only):
            d = cfg["targets_dir"]
            _atomic_write(os.path.join(d, "workers.json"), json.dumps(file_sd(workers), indent=1) + "\n")
            _atomic_write(os.path.join(d, "hunter.prom"), self.last_metrics)
        return {
            "workers": [dataclasses.asdict(w) for w in workers],
            "spot_requests": [dataclasses.asdict(r) for r in requests],
            "reconcile": [(a, i) for a, i, _ in actions],
            "spend_usd_per_hour": spend, "budget_usd_per_hour": budget,
            "workers_alive": alive, "max_workers": max_workers,
            "candidates": [dataclasses.asdict(c) for c in cands],
            "run_instances": launch, "launched": launched,
            "hygiene": hyg, "litellm_ok": litellm_ok,
        }


def _table(result: dict) -> str:
    rows = ["  score  units/$  price   region           az                 type            status",
            "  -----  -------  ------  ---------------  -----------------  --------------  ------"]
    for c in result["candidates"]:
        price = c["price"] if c["price"] is not None else float("nan")
        upp = c["units"] / price if c["price"] else 0
        rows.append(f"  {c['score']:>5}  {upp:>7.3f}  {price:>6.2f}  {c['region']:<15}  {c['az']:<17}  "
                    f"{c['type']:<14}  {c['reason'] or 'OK'}")
    rows.append(f"  spend {result['spend_usd_per_hour']:.2f} / budget {result['budget_usd_per_hour']:.2f} $/h; "
                f"workers {result['workers_alive']} / {result['max_workers']}")
    if result["run_instances"]:
        rows.append("  run_instances(" + json.dumps(result["run_instances"], default=str) + ")")
    else:
        rows.append("  no launch")
    return "\n".join(rows)


def _json_default(o):
    if isinstance(o, dt.datetime):
        return o.isoformat()
    return str(o)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--config", default="/opt/llmstack/fleet.yaml")
    ap.add_argument("--infra", default="/opt/llmstack/fleet-infra.json")
    ap.add_argument("--dry-run", action="store_true", help="inventory + reconcile read-only, print ranking and the run_instances call")
    ap.add_argument("--rank-only", action="store_true", help="only the ranking table (no LiteLLM, no hygiene)")
    ap.add_argument("--once", action="store_true", help="one tick then exit (default unless --interval)")
    ap.add_argument("--interval", type=int, default=0, help="loop every N seconds")
    ap.add_argument("--serve-metrics", metavar="HOST:PORT", help="serve the last tick's metrics text")
    ap.add_argument("--json", action="store_true", help="machine-readable tick result on stdout")
    a = ap.parse_args(argv)
    logging.basicConfig(stream=sys.stderr, level=logging.INFO, format="hunter: %(levelname)s %(message)s")

    cfg = load_config(a.config)
    infra = load_infra(a.infra)
    template = load_template(cfg["litellm_config"], {p["template_group"] for p in cfg["profiles"].values()})
    key = os.environ.get("LITELLM_MASTER_KEY")
    if not key and not a.rank_only:
        log.warning("LITELLM_MASTER_KEY not set: LiteLLM calls will fail with 401")
    if boto3 is None:
        raise SystemExit("boto3 missing: pip install -r requirements.txt")
    clients: dict[str, object] = {}
    ec2_for = lambda region: clients.setdefault(region, boto3.client("ec2", region_name=region))  # noqa: E731
    h = Hunter(cfg, infra, template, ec2_for, LiteLLM(cfg["litellm_url"], key))
    srv = serve_metrics(a.serve_metrics) if a.serve_metrics else None
    interval = 0 if (a.once or a.dry_run or a.rank_only) else a.interval
    while True:
        t0 = time.monotonic()
        try:
            res = h.tick(dry_run=a.dry_run, rank_only=a.rank_only)
            if srv:
                srv.metrics_text = h.last_metrics
            if a.json:
                print(json.dumps(res, default=_json_default, indent=1))
            elif a.dry_run or a.rank_only:
                print(_table(res))
        except Exception as e:  # a failed tick must not kill the loop (systemd would restart-loop)
            log.exception("tick failed: %s", _redact(e))
            if not interval:
                return 1
        if not interval:
            return 0
        time.sleep(max(1.0, interval - (time.monotonic() - t0)))


if __name__ == "__main__":
    sys.exit(main())
