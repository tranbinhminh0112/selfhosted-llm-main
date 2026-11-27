"""Offline tests for hunter.py: fake EC2 clients + fake LiteLLM, no network.
Run: cd ops/fleet/spot-hunter && python3 -m pytest -q
"""
import datetime as dt
import importlib.util
import json
import os
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("hunter", os.path.join(HERE, "..", "hunter.py"))
hunter = importlib.util.module_from_spec(spec)
sys.modules["hunter"] = hunter
spec.loader.exec_module(hunter)

NOW = dt.datetime(2026, 9, 12, 6, 0, tzinfo=dt.timezone.utc)

CFG = {
    **hunter.DEFAULTS,
    "budget_usd_per_hour": 40.0, "max_workers": 2,
    "regions": ["ap-northeast-1", "us-west-2"],
    "region_priority": ["ap-northeast-1", "us-west-2"],
    "profiles": {
        "sm120-nvfp4-tp4": {"instance_type": "g7e.24xlarge", "capacity_units": 1, "max_price": 16.6,
                            "max_parallel_requests": 32, "model_group": "glm-5-3-flash",
                            "fast_group": "glm-5-3-flash-fast", "template_group": "glm-5-3-flash"},
        "hopper-fp8-tp8": {"instance_type": "p5.48xlarge", "capacity_units": 4, "max_price": 55.0,
                           "max_parallel_requests": 64, "model_group": "glm-5-3-flash",
                           "fast_group": "glm-5-3-flash-fast", "template_group": "glm-5-3-flash"},
        # same instance type, different model: the case `types:` could not express
        "hopper-deepseek-v41-tp8": {"instance_type": "p5.48xlarge", "capacity_units": 4, "max_price": 55.0,
                                    "max_parallel_requests": 32, "model_group": "deepseek-v41-flash",
                                    "fast_group": None, "template_group": "glm-5-3-flash"},
    },
}
PROFILE_FOR_TYPE = {"g7e.24xlarge": "sm120-nvfp4-tp4", "p5.48xlarge": "hopper-fp8-tp8"}
INFRA = {
    "ap-northeast-1": {"vpc_cidr": "10.1.0.0/16", "sg_id": "sg-1",
                       "subnets_by_az": {"ap-northeast-1a": "subnet-1a", "ap-northeast-1c": "subnet-1c"},
                       "launch_templates": {"sm120-nvfp4-tp4": {"id": "lt-g7e-tk", "name": "x"},
                                            "hopper-fp8-tp8": {"id": "lt-p5-tk", "name": "y"},
                                            "hopper-deepseek-v41-tp8": {"id": "lt-ds-tk", "name": "z"}}},
    "us-west-2": {"vpc_cidr": "10.2.0.0/16", "sg_id": "sg-2",
                  "subnets_by_az": {"us-west-2a": "subnet-2a"},
                  "launch_templates": {"sm120-nvfp4-tp4": {"id": "lt-g7e-us", "name": "x"}}},
}
TEMPLATE = {
    "glm-5-3-flash": {"litellm_params": {"model": "hosted_vllm/glm-5-3-flash", "api_base": "http://172.17.0.1:8001/v1",
                                         "api_key": "none", "max_parallel_requests": 32, "rpm": 600,
                                         "input_cost_per_token": 1e-7},
                      "model_info": {"supported_endpoints": ["/v1/messages"], "input_cost_per_token": 1e-7}},
    "glm-5-3-flash-fast": {"litellm_params": {"model": "hosted_vllm/glm-5-3-flash", "api_base": "http://172.17.0.1:8001/v1",
                                              "api_key": "none", "max_parallel_requests": 4,
                                              "extra_body": {"chat_template_kwargs": {"reasoning_effort": "low"}}},
                           "model_info": {"supported_endpoints": ["/v1/messages"]}},
}


def W(id_, region="ap-northeast-1", az="ap-northeast-1c", type_="g7e.24xlarge", ec2="running",
      ip="10.1.0.5", glm="ready", health=200, launch=NOW - dt.timedelta(minutes=5), since=None, sr="sir-1",
      profile=None):
    return hunter.Worker(id=id_, region=region, az=az, type=type_, ec2_state=ec2, private_ip=ip,
                         profile=profile or PROFILE_FOR_TYPE[type_], glm_state=glm, launch_time=launch,
                         spot_request_id=sr, state_since=since, health=health)


# ------------------------------------------------------------------ fakes
class FakePaginator:
    def __init__(self, pages):
        self.pages = pages

    def paginate(self, **kw):
        return self.pages


class FakeEC2:
    def __init__(self, region, instances=(), requests=(), prices=(), zones=(), scores=()):
        self.region, self.calls = region, []
        self._pages = {
            "describe_instances": [{"Reservations": [{"Instances": list(instances)}]}],
            "describe_spot_instance_requests": [{"SpotInstanceRequests": list(requests)}],
            "describe_spot_price_history": [{"SpotPriceHistory": list(prices)}],
        }
        self.zones, self.scores = list(zones), list(scores)

    def get_paginator(self, name):
        return FakePaginator(self._pages[name])

    def describe_availability_zones(self, **kw):
        return {"AvailabilityZones": self.zones}

    def get_spot_placement_scores(self, **kw):
        self.calls.append(("get_spot_placement_scores", kw))
        return {"SpotPlacementScores": [s for s in self.scores if s["_type"] == kw["InstanceTypes"][0]]}

    def run_instances(self, **kw):
        self.calls.append(("run_instances", kw))
        return {"Instances": [{"InstanceId": "i-new0000000000001"}]}

    def __getattr__(self, name):  # stop/terminate/cancel/create_tags: record only
        def f(**kw):
            self.calls.append((name, kw))
            return {}
        return f


class FakeLiteLLM:
    def __init__(self, current=()):
        self.current, self.calls = list(current), []

    def list(self):
        return list(self.current)

    def add(self, dep):
        self.calls.append(("add", dep["model_info"]["id"]))

    def delete(self, id_):
        self.calls.append(("delete", id_))

    def block(self, id_):
        self.calls.append(("block", id_))

    def unblock(self, id_):
        self.calls.append(("unblock", id_))


def dep(id_, name="glm-5-3-flash", blocked=False):
    return {"model_name": name, "litellm_params": {"model": "hosted_vllm/glm-5-3-flash"},
            "model_info": {"id": id_, "db_model": True, "blocked": blocked}}


# ------------------------------------------------------------------ ranking
def scores_of(extra=None):
    return {("ap-northeast-1", "ap-northeast-1c", "g7e.24xlarge"): 9,
            ("ap-northeast-1", "ap-northeast-1a", "g7e.24xlarge"): 9,
            ("us-west-2", "us-west-2a", "g7e.24xlarge"): 9,
            ("ap-northeast-1", "ap-northeast-1c", "p5.48xlarge"): 7, **(extra or {})}


PRICES = {("ap-northeast-1", "ap-northeast-1c", "g7e.24xlarge"): 13.0,
          ("ap-northeast-1", "ap-northeast-1a", "g7e.24xlarge"): 14.0,
          ("us-west-2", "us-west-2a", "g7e.24xlarge"): 12.0,
          ("ap-northeast-1", "ap-northeast-1c", "p5.48xlarge"): 40.0}


def test_rank_score_first_then_units_per_price_then_region_priority():
    r = hunter.rank(scores_of(), PRICES, CFG, INFRA, spend=0.0)
    order = [(c.region, c.az, c.type) for c in r]
    # all g7e pools score 9; cheapest units/$ first (us-west-2 at 12.0), p5 (score 7) last
    assert order[0] == ("us-west-2", "us-west-2a", "g7e.24xlarge")
    assert order[1] == ("ap-northeast-1", "ap-northeast-1c", "g7e.24xlarge")
    assert order[-1] == ("ap-northeast-1", "ap-northeast-1c", "p5.48xlarge")
    assert all(c.eligible for c in r)
    # ONE candidate per (pool, profile): the p5 pool yields both p5 profiles, which
    # tie on score/units/price and so keep config order (stable sort).
    p5 = [c for c in r if c.type == "p5.48xlarge"]
    assert [c.profile for c in p5] == ["hopper-fp8-tp8", "hopper-deepseek-v41-tp8"]
    assert [c.profile for c in r if c.type == "g7e.24xlarge"] == ["sm120-nvfp4-tp4"] * 3
    # score beats price: a score-10 pool at a worse price wins
    r = hunter.rank(scores_of({("ap-northeast-1", "ap-northeast-1a", "g7e.24xlarge"): 10}), PRICES, CFG, INFRA, 0.0)
    assert (r[0].az, r[0].score) == ("ap-northeast-1a", 10)


def test_rank_region_priority_breaks_exact_ties():
    prices = {**PRICES, ("us-west-2", "us-west-2a", "g7e.24xlarge"): 13.0}
    r = hunter.rank(scores_of(), prices, CFG, INFRA, 0.0)
    # 1c (Tokyo) and us-west-2a both 9 @ 13.0 -> region_priority puts Tokyo first
    assert (r[0].region, r[0].az) == ("ap-northeast-1", "ap-northeast-1c")
    assert r[1].region == "us-west-2"


def test_rank_filters_max_price_budget_and_missing_infra():
    prices = {**PRICES, ("ap-northeast-1", "ap-northeast-1c", "g7e.24xlarge"): 17.0}
    scores = scores_of({("us-west-2", "us-west-2b", "g7e.24xlarge"): 10,   # no subnet
                        ("us-west-2", "us-west-2a", "p5.48xlarge"): 10})   # no p5 LT in us-west-2
    prices[("us-west-2", "us-west-2b", "g7e.24xlarge")] = 10.0
    prices[("us-west-2", "us-west-2a", "p5.48xlarge")] = 30.0
    r = {(c.region, c.az, c.type, c.profile): c for c in hunter.rank(scores, prices, CFG, INFRA, spend=28.0)}
    assert r[("ap-northeast-1", "ap-northeast-1c", "g7e.24xlarge", "sm120-nvfp4-tp4")].reason == "over-max-price"
    assert r[("ap-northeast-1", "ap-northeast-1c", "p5.48xlarge", "hopper-fp8-tp8")].reason == "over-budget"   # 28 + 40 > 40
    assert r[("ap-northeast-1", "ap-northeast-1c", "p5.48xlarge", "hopper-deepseek-v41-tp8")].reason == "over-budget"
    assert r[("ap-northeast-1", "ap-northeast-1a", "g7e.24xlarge", "sm120-nvfp4-tp4")].reason == "over-budget"   # 28 + 14 > 40
    assert r[("us-west-2", "us-west-2b", "g7e.24xlarge", "sm120-nvfp4-tp4")].reason == "no-infra"
    # no p5 launch template in us-west-2 -> BOTH p5 profiles are no-infra there
    assert r[("us-west-2", "us-west-2a", "p5.48xlarge", "hopper-fp8-tp8")].reason == "no-infra"
    assert r[("us-west-2", "us-west-2a", "p5.48xlarge", "hopper-deepseek-v41-tp8")].reason == "no-infra"
    eligible = [c for c in r.values() if c.eligible]
    assert [(c.region, c.az) for c in eligible] == [("us-west-2", "us-west-2a")]   # 28 + 12 <= 40
    # eligible sort first regardless of score
    assert hunter.rank(scores, prices, CFG, INFRA, 28.0)[0].eligible


def test_rank_without_infra_marks_everything():
    r = hunter.rank(scores_of(), PRICES, CFG, {}, 0.0)
    assert r and all(c.reason == "no-infra" for c in r)


def test_launch_request_shape():
    c = hunter.Candidate("ap-northeast-1", "ap-northeast-1c", "g7e.24xlarge", "sm120-nvfp4-tp4", 9, 13.0, 1.0, "subnet-1c", "lt-g7e-tk")
    req = hunter.launch_request(c, NOW)
    assert req["LaunchTemplate"] == {"LaunchTemplateId": "lt-g7e-tk"}
    assert req["SubnetId"] == "subnet-1c" and req["MinCount"] == req["MaxCount"] == 1
    kinds = {t["ResourceType"]: {x["Key"]: x["Value"] for x in t["Tags"]} for t in req["TagSpecifications"]}
    assert kinds["instance"]["glm-launched-by"] == "hunter" and kinds["instance"]["glm-state"] == "booting"
    assert kinds["spot-instances-request"]["glm-launched-at"] == "2026-09-12T06:00:00Z"


# ------------------------------------------------------------------ reconcile
def test_reconcile_add_delete_block_unblock():
    workers = [
        W("i-0aaaaaaaaaaaaaaa1"),                                    # serving, not registered -> add x2
        W("i-0bbbbbbbbbbbbbbb2", ip="10.1.0.6", health=503),        # draining -> block
        W("i-0ccccccccccccccc3", ip="10.1.0.7", ec2="stopping"),    # stopping -> block (already blocked: nothing)
        W("i-0ddddddddddddddd4", ip="10.1.0.8", ec2="stopped", health=None),  # stopped -> delete
        W("i-0eeeeeeeeeeeeeee5", ip="10.1.0.9", health=200),        # healthy again -> unblock
        W("i-0fffffffffffffff6", ip="10.1.0.10", glm="booting", health=None),  # booting -> not added
        W("i-0a0a0a0a0a0a0a0a7", ip="10.1.0.11", glm="failed:preflight", health=None),
    ]
    current = [
        dep("glm-primary"), dep("glm-primary-fast", "glm-5-3-flash-fast"),   # Tokyo YAML: never touched
        dep("i-0bbbbbbbbbbbbbbb2"), dep("i-0bbbbbbbbbbbbbbb2-fast", "glm-5-3-flash-fast"),
        dep("i-0ccccccccccccccc3", blocked=True),
        dep("i-0ddddddddddddddd4"), dep("i-0ddddddddddddddd4-fast", "glm-5-3-flash-fast"),
        dep("i-0eeeeeeeeeeeeeee5", blocked=True), dep("i-0eeeeeeeeeeeeeee5-fast", "glm-5-3-flash-fast"),
        dep("i-0f0f0f0f0f0f0f0f9"),   # instance gone from every region -> delete
    ]
    acts = hunter.plan_reconcile(workers, current, TEMPLATE, CFG["profiles"])
    got = sorted((a, i) for a, i, _ in acts)
    assert got == sorted([
        ("add", "i-0aaaaaaaaaaaaaaa1"), ("add", "i-0aaaaaaaaaaaaaaa1-fast"),
        ("block", "i-0bbbbbbbbbbbbbbb2"), ("block", "i-0bbbbbbbbbbbbbbb2-fast"),
        ("delete", "i-0ddddddddddddddd4"), ("delete", "i-0ddddddddddddddd4-fast"),
        ("unblock", "i-0eeeeeeeeeeeeeee5"),
        ("delete", "i-0f0f0f0f0f0f0f0f9"),
    ])
    add = {i: p for a, i, p in acts if a == "add"}
    base, fast = add["i-0aaaaaaaaaaaaaaa1"], add["i-0aaaaaaaaaaaaaaa1-fast"]
    assert base["model_name"] == "glm-5-3-flash" and fast["model_name"] == "glm-5-3-flash-fast"
    assert base["litellm_params"]["api_base"] == "http://10.1.0.5:8001/v1"
    assert base["litellm_params"]["max_parallel_requests"] == 32 and base["litellm_params"]["rpm"] == 600
    assert base["litellm_params"]["input_cost_per_token"] == 1e-7           # pricing copied (both places)
    assert base["model_info"]["input_cost_per_token"] == 1e-7
    assert fast["litellm_params"]["extra_body"] == {"chat_template_kwargs": {"reasoning_effort": "low"}}
    assert fast["litellm_params"]["max_parallel_requests"] == 4
    mi = base["model_info"]
    assert mi["id"] == "i-0aaaaaaaaaaaaaaa1" and mi["box"] == "i-0aaaaaaaaaaaaaaa1"
    assert mi["cooldown_time"] == 300 and mi["allowed_fails_policy"] == {"InternalServerErrorAllowedFails": 0}
    assert mi["region"] == "ap-northeast-1" and mi["profile"] == "sm120-nvfp4-tp4"
    assert mi["supported_endpoints"] == ["/v1/messages"]
    # the p5 profile gets its own slot count
    acts = hunter.plan_reconcile([W("i-0aaaaaaaaaaaaaaa1", type_="p5.48xlarge")], [], TEMPLATE, CFG["profiles"])
    assert {p["litellm_params"]["max_parallel_requests"] for a, i, p in acts if i == "i-0aaaaaaaaaaaaaaa1"} == {64}


def test_reconcile_noop_when_in_sync():
    current = [dep("i-0aaaaaaaaaaaaaaa1"), dep("i-0aaaaaaaaaaaaaaa1-fast", "glm-5-3-flash-fast"), dep("glm-primary")]
    assert hunter.plan_reconcile([W("i-0aaaaaaaaaaaaaaa1")], current, TEMPLATE, CFG["profiles"]) == []


def test_apply_reconcile_survives_litellm_errors(caplog):
    class Broken(FakeLiteLLM):
        def add(self, dep):
            raise RuntimeError("POST /model/new -> 500: token sk-abc123XYZ leaked")
    ll = Broken()
    n = hunter.apply_reconcile(ll, [("add", "i-0aaaaaaaaaaaaaaa1", {"model_info": {"id": "x"}}), ("delete", "i-0b", None)], dry_run=False)
    assert n == 1 and ll.calls == [("delete", "i-0b")]
    assert "sk-abc123XYZ" not in caplog.text and "sk-REDACTED" in caplog.text
    ll = FakeLiteLLM()
    assert hunter.apply_reconcile(ll, [("block", "i-0b", None)], dry_run=True) == 0 and ll.calls == []


# ------------------------------------------------------------------ tick: budget cap
def inst(id_, az="ap-northeast-1c", type_="g7e.24xlarge", state="running", ip="10.1.0.5", glm="ready",
         launch=NOW - dt.timedelta(minutes=5), reason=None, sir="sir-1"):
    tags = [{"Key": "glm-role", "Value": "worker"}, {"Key": "glm-fleet", "Value": "v1"},
            {"Key": "glm-profile", "Value": PROFILE_FOR_TYPE[type_]}]
    if glm:
        tags.append({"Key": "glm-state", "Value": glm})
    d = {"InstanceId": id_, "InstanceType": type_, "Placement": {"AvailabilityZone": az},
         "State": {"Name": state}, "PrivateIpAddress": ip, "Tags": tags, "LaunchTime": launch,
         "SpotInstanceRequestId": sir}
    if reason:
        d["StateTransitionReason"] = reason
    return d


def price(az, type_, p):
    return {"AvailabilityZone": az, "InstanceType": type_, "SpotPrice": str(p), "ProductDescription": "Linux/UNIX"}


def make_env(tokyo_instances=(), us_instances=(), tokyo_requests=(), cfg=CFG, infra=INFRA, litellm=None, tmp=None):
    tokyo = FakeEC2("ap-northeast-1", instances=tokyo_instances, requests=tokyo_requests,
                    prices=[price("ap-northeast-1c", "g7e.24xlarge", 13.0), price("ap-northeast-1a", "g7e.24xlarge", 14.0),
                            price("ap-northeast-1c", "p5.48xlarge", 40.0)],
                    zones=[{"ZoneId": "apne1-az4", "ZoneName": "ap-northeast-1c"}, {"ZoneId": "apne1-az1", "ZoneName": "ap-northeast-1a"}],
                    scores=[{"Region": "ap-northeast-1", "AvailabilityZoneId": "apne1-az4", "Score": 9, "_type": "g7e.24xlarge"},
                            {"Region": "ap-northeast-1", "AvailabilityZoneId": "apne1-az1", "Score": 8, "_type": "g7e.24xlarge"},
                            {"Region": "us-west-2", "AvailabilityZoneId": "usw2-az1", "Score": 9, "_type": "g7e.24xlarge"},
                            {"Region": "ap-northeast-1", "AvailabilityZoneId": "apne1-az4", "Score": 6, "_type": "p5.48xlarge"}])
    us = FakeEC2("us-west-2", instances=us_instances, prices=[price("us-west-2a", "g7e.24xlarge", 12.0)],
                 zones=[{"ZoneId": "usw2-az1", "ZoneName": "us-west-2a"}])
    clients = {"ap-northeast-1": tokyo, "us-west-2": us}
    cfg = dict(cfg, targets_dir=str(tmp)) if tmp is not None else cfg
    h = hunter.Hunter(cfg, infra, TEMPLATE, lambda r: clients[r], litellm or FakeLiteLLM(),
                      health=lambda ip: {"10.1.0.5": 200, "10.1.0.6": 503}.get(ip))
    return h, tokyo, us


def launched(ec2):
    return [kw for name, kw in ec2.calls if name == "run_instances"]


def test_tick_launches_top_candidate_when_under_budget(tmp_path):
    h, tokyo, us = make_env(tmp=tmp_path)
    res = h.tick()
    # us-west-2a: score 9 @ 12.0 beats Tokyo 1c: score 9 @ 13.0
    assert res["launched"] == "i-new0000000000001" and len(launched(us)) == 1 and launched(tokyo) == []
    assert launched(us)[0]["SubnetId"] == "subnet-2a" and launched(us)[0]["LaunchTemplate"]["LaunchTemplateId"] == "lt-g7e-us"
    assert h.launches == 1
    # placement scores: one call per type, all regions, single AZ, capacity 1
    calls = [kw for n, kw in tokyo.calls if n == "get_spot_placement_scores"]
    assert len(calls) == 2 and all(kw["SingleAvailabilityZone"] and kw["TargetCapacity"] == 1 for kw in calls)
    assert {tuple(kw["InstanceTypes"]) for kw in calls} == {("g7e.24xlarge",), ("p5.48xlarge",)}
    assert all(kw["RegionNames"] == ["ap-northeast-1", "us-west-2"] for kw in calls)


def test_tick_no_launch_when_spend_at_budget(tmp_path):
    cfg = dict(CFG, budget_usd_per_hour=13.0, max_workers=5)
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1")], cfg=cfg, tmp=tmp_path)
    res = h.tick()
    assert res["spend_usd_per_hour"] == 13.0 and res["launched"] is None and launched(us) == launched(tokyo) == []


def test_tick_no_launch_when_workers_at_max(tmp_path):
    cfg = dict(CFG, max_workers=1)
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1")], cfg=cfg, tmp=tmp_path)
    assert h.tick()["launched"] is None and launched(us) == []
    # a booting (pending) worker counts too
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1", state="pending", glm="booting")], cfg=cfg, tmp=tmp_path)
    assert h.tick()["launched"] is None and launched(us) == []


def test_tick_budget_zero_launches_nothing_but_still_reconciles(tmp_path):
    ll = FakeLiteLLM()
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1")], cfg=dict(CFG, budget_usd_per_hour=0), litellm=ll, tmp=tmp_path)
    res = h.tick()
    assert res["launched"] is None and launched(us) == []
    assert sorted(ll.calls) == [("add", "i-0aaaaaaaaaaaaaaa1"), ("add", "i-0aaaaaaaaaaaaaaa1-fast")]


def test_tick_remaining_budget_excludes_expensive_pool(tmp_path):
    # spend 13 (one g7e) + budget 30 -> only pools <= 17 fit: p5 @ 40 is over-budget
    cfg = dict(CFG, budget_usd_per_hour=30.0, max_workers=3)
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1")], cfg=cfg, tmp=tmp_path)
    res = h.tick()
    reasons = {(c["region"], c["az"], c["type"], c["profile"]): c["reason"] for c in res["candidates"]}
    assert reasons[("ap-northeast-1", "ap-northeast-1c", "p5.48xlarge", "hopper-fp8-tp8")] == "over-budget"
    assert reasons[("ap-northeast-1", "ap-northeast-1c", "p5.48xlarge", "hopper-deepseek-v41-tp8")] == "over-budget"
    assert res["run_instances"]["SubnetId"] == "subnet-2a"


def test_tick_refuses_to_launch_without_infra(tmp_path):
    h, tokyo, us = make_env(infra={}, tmp=tmp_path)
    res = h.tick()
    assert res["launched"] is None and res["run_instances"] is None and launched(us) == launched(tokyo) == []
    assert res["candidates"] and all(c["reason"] == "no-infra" for c in res["candidates"])


def test_dry_run_touches_nothing(tmp_path):
    ll = FakeLiteLLM()
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1")], litellm=ll, tmp=tmp_path)
    res = h.tick(dry_run=True)
    assert res["run_instances"] is not None and res["launched"] is None
    assert launched(us) == [] and ll.calls == []
    assert res["reconcile"] == [("add", "i-0aaaaaaaaaaaaaaa1"), ("add", "i-0aaaaaaaaaaaaaaa1-fast")]
    assert not os.path.exists(tmp_path / "workers.json")
    table = hunter._table(res)
    assert "run_instances(" in table and "us-west-2a" in table


def test_tick_survives_litellm_down(tmp_path):
    class Down(FakeLiteLLM):
        def list(self):
            raise RuntimeError("connection refused")
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1")], litellm=Down(), tmp=tmp_path)
    res = h.tick()
    assert res["litellm_ok"] is False and res["reconcile"] == []
    assert "glm_fleet_litellm_up 0" in h.last_metrics
    assert res["launched"] is not None   # hunting is independent of LiteLLM


# ------------------------------------------------------------------ hygiene
def test_hygiene_boot_timeout_and_failed_workers():
    ws = [W("i-0aaaaaaaaaaaaaaa1", glm="booting", health=None, launch=NOW - dt.timedelta(minutes=31)),
          W("i-0bbbbbbbbbbbbbbb2", glm="booting", health=None, launch=NOW - dt.timedelta(minutes=29)),
          W("i-0ccccccccccccccc3", glm=None, health=None, launch=NOW - dt.timedelta(minutes=45)),   # bootstrap never tagged
          W("i-0ddddddddddddddd4", glm="failed:preflight", health=None),
          W("i-0eeeeeeeeeeeeeee5", glm="booting", ec2="stopped", health=None, launch=NOW - dt.timedelta(hours=2)),
          W("i-0fffffffffffffff6", launch=NOW - dt.timedelta(hours=9))]   # ready: untouched
    acts = hunter.plan_hygiene(ws, [], CFG, NOW)
    assert acts == [("stop", "ap-northeast-1", "i-0aaaaaaaaaaaaaaa1", "boot-timeout"),
                    ("stop", "ap-northeast-1", "i-0ccccccccccccccc3", "boot-timeout"),
                    ("stop", "ap-northeast-1", "i-0ddddddddddddddd4", "failed:preflight")]


def test_hygiene_stale_requests():
    reqs = [hunter.SpotRequest("sir-old", "ap-northeast-1", "disabled", "i-0aaaaaaaaaaaaaaa1", NOW - dt.timedelta(hours=7)),
            hunter.SpotRequest("sir-new", "ap-northeast-1", "disabled", "i-0bbbbbbbbbbbbbbb2", NOW - dt.timedelta(hours=1)),
            hunter.SpotRequest("sir-run", "ap-northeast-1", "active", "i-0ccccccccccccccc3", NOW - dt.timedelta(hours=9)),
            hunter.SpotRequest("sir-reason", "ap-northeast-1", "disabled", "i-0ddddddddddddddd4", None)]
    ws = [W("i-0aaaaaaaaaaaaaaa1", ec2="stopped", health=None),
          W("i-0bbbbbbbbbbbbbbb2", ec2="stopped", health=None),
          W("i-0ccccccccccccccc3"),
          W("i-0ddddddddddddddd4", ec2="stopped", health=None,
            since=hunter._reason_time("Server.SpotInstanceTermination: Spot instance stopped (2026-09-11 20:00:00 GMT)"))]
    acts = hunter.plan_hygiene(ws, reqs, CFG, NOW)
    assert acts == [("cancel", "ap-northeast-1", "sir-old", "stale-request"),
                    ("terminate", "ap-northeast-1", "i-0aaaaaaaaaaaaaaa1", "stale-request"),
                    ("cancel", "ap-northeast-1", "sir-reason", "stale-request"),
                    ("terminate", "ap-northeast-1", "i-0ddddddddddddddd4", "stale-request")]


def test_apply_hygiene_calls_and_dry_run():
    ec2 = FakeEC2("ap-northeast-1")
    acts = [("stop", "ap-northeast-1", "i-0a", "boot-timeout"), ("cancel", "ap-northeast-1", "sir-1", "stale-request"),
            ("terminate", "ap-northeast-1", "i-0a", "stale-request")]
    hunter.apply_hygiene(lambda r: ec2, acts, dry_run=True)
    assert ec2.calls == []
    hunter.apply_hygiene(lambda r: ec2, acts, dry_run=False)
    assert [n for n, _ in ec2.calls] == ["create_tags", "stop_instances", "cancel_spot_instance_requests", "terminate_instances"]
    assert ec2.calls[0][1]["Tags"] == [{"Key": "glm-state", "Value": "failed:boot-timeout"}]


def test_inventory_skips_foreign_spot_requests():
    ec2 = FakeEC2("ap-northeast-1", instances=[inst("i-0aaaaaaaaaaaaaaa1", sir="sir-ours")],
                  requests=[{"SpotInstanceRequestId": "sir-ours", "State": "active", "InstanceId": "i-0aaaaaaaaaaaaaaa1", "Status": {}},
                            {"SpotInstanceRequestId": "sir-tagged", "State": "open", "Tags": [{"Key": "glm-role", "Value": "worker"}], "Status": {"UpdateTime": NOW}},
                            {"SpotInstanceRequestId": "sir-other", "State": "active", "InstanceId": "i-0notours000000000"}])
    ws, rs = hunter.inventory(lambda r: ec2, ["ap-northeast-1"])
    assert [w.id for w in ws] == ["i-0aaaaaaaaaaaaaaa1"] and ws[0].profile == "sm120-nvfp4-tp4"
    assert sorted(r.id for r in rs) == ["sir-ours", "sir-tagged"]


# ------------------------------------------------------------------ outputs
def test_file_sd_and_textfile(tmp_path):
    ws = [W("i-0bbbbbbbbbbbbbbb2", ip="10.1.0.6", health=503), W("i-0aaaaaaaaaaaaaaa1"),
          W("i-0ccccccccccccccc3", ec2="stopped", health=None), W("i-0ddddddddddddddd4", ip=None, glm="booting", health=None)]
    sd = hunter.file_sd(ws)
    assert [e["targets"] for e in sd] == [["10.1.0.5:8001"], ["10.1.0.6:8001"]]
    assert sd[0]["labels"] == {"box": "i-0aaaaaaaaaaaaaaa1", "region": "ap-northeast-1", "az": "ap-northeast-1c",
                               "type": "g7e.24xlarge", "profile": "sm120-nvfp4-tp4"}
    cands = hunter.rank(scores_of(), PRICES, CFG, INFRA, 0.0)
    txt = hunter.metrics_text(ws, cands, PRICES, 26.0, CFG, 3, 1_700_000_000.0, True)
    assert 'glm_fleet_workers{state="serving"} 1' in txt
    assert 'glm_fleet_workers{state="draining"} 1' in txt
    assert 'glm_fleet_workers{state="stopped"} 1' in txt and 'glm_fleet_workers{state="booting"} 1' in txt
    assert "glm_fleet_spend_usd_per_hour 26.0000" in txt and "glm_fleet_budget_usd_per_hour 40.0000" in txt
    assert "glm_fleet_launches_total 3" in txt and "glm_fleet_last_tick_timestamp 1700000000" in txt
    assert 'glm_fleet_candidates{region="us-west-2",az="us-west-2a",type="g7e.24xlarge",eligible="1"} 9' in txt
    assert 'glm_fleet_spot_price{region="ap-northeast-1",az="ap-northeast-1c",type="p5.48xlarge"} 40.0000' in txt
    assert txt.endswith("\n") and "sk-" not in txt
    # writers: atomic, valid JSON, no temp file left behind
    hunter._atomic_write(str(tmp_path / "d" / "workers.json"), json.dumps(sd))
    assert json.load(open(tmp_path / "d" / "workers.json")) == sd
    assert os.listdir(tmp_path / "d") == ["workers.json"]


def test_tick_writes_outputs(tmp_path):
    h, tokyo, us = make_env(tokyo_instances=[inst("i-0aaaaaaaaaaaaaaa1")], tmp=tmp_path)
    h.tick()
    sd = json.load(open(tmp_path / "workers.json"))
    assert sd[0]["labels"]["box"] == "i-0aaaaaaaaaaaaaaa1"
    prom = open(tmp_path / "hunter.prom").read()
    assert prom == h.last_metrics and "glm_fleet_spend_usd_per_hour 13.0000" in prom


def test_metrics_server_serves_last_text():
    import urllib.request
    srv = hunter.serve_metrics("127.0.0.1:0")
    try:
        srv.metrics_text = "glm_fleet_workers 1\n"
        port = srv.server_address[1]
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/metrics", timeout=3) as r:
            assert r.read() == b"glm_fleet_workers 1\n" and r.headers["Content-Type"].startswith("text/plain")
        with pytest.raises(urllib.error.HTTPError):
            urllib.request.urlopen(f"http://127.0.0.1:{port}/nope", timeout=3)
    finally:
        srv.shutdown()


def test_load_template_and_config(tmp_path):
    import yaml
    cfgp = tmp_path / "fleet.yaml"
    cfgp.write_text(open(os.path.join(HERE, "..", "fleet.example.yaml")).read())
    cfg = hunter.load_config(str(cfgp))
    assert cfg["budget_usd_per_hour"] == 40 and cfg["max_workers"] == 2
    # fleet.example.yaml ships only the live profile; GLM was retired 2026-09-16
    assert list(cfg["profiles"]) == ["hopper-deepseek-v41-tp8"]
    p = cfg["profiles"]["hopper-deepseek-v41-tp8"]
    assert p["max_parallel_requests"] == 32 and p["instance_type"] == "p5.48xlarge"
    assert p["model_group"] == "deepseek-v41-flash" and p["fast_group"] is None
    assert cfg["region_priority"][0] == "ap-northeast-1" and cfg["stale_request_hours"] == 6
    llp = tmp_path / "litellm-config.yaml"
    llp.write_text(yaml.safe_dump({"model_list": [
        {"model_name": "glm-5-3-flash", "litellm_params": {"model": "hosted_vllm/glm-5-3-flash", "rpm": 600}, "model_info": {"id": "glm-primary"}},
        {"model_name": "glm-5-3-flash-fast", "litellm_params": {"model": "hosted_vllm/glm-5-3-flash"}, "model_info": {}}]}))
    t = hunter.load_template(str(llp), {"glm-5-3-flash", "glm-5-3-flash-fast"})
    assert t["glm-5-3-flash"]["litellm_params"]["rpm"] == 600
    llp.write_text(yaml.safe_dump({"model_list": [{"model_name": "other", "litellm_params": {"model": "x"}}]}))
    with pytest.raises(SystemExit):
        hunter.load_template(str(llp), {"glm-5-3-flash", "glm-5-3-flash-fast"})
    assert hunter.load_infra(str(tmp_path / "missing.json")) == {}


def test_redact():
    assert hunter._redact("Bearer sk-1234abcd_XYZ done") == "Bearer sk-REDACTED done"


# ------------------------------------------------- two models on one instance type
def test_two_profiles_share_an_instance_type_and_register_into_different_groups():
    """The case the legacy `types:` map could not express: a GLM p5 and a DeepSeek p5
    are the same instance type but must land in different LiteLLM model groups."""
    glm = W("i-0aaaaaaaaaaaaaaa1", type_="p5.48xlarge", ip="10.1.0.5", profile="hopper-fp8-tp8")
    ds = W("i-0bbbbbbbbbbbbbbb2", type_="p5.48xlarge", ip="10.1.0.6", profile="hopper-deepseek-v41-tp8")
    deps = hunter.worker_deployments(glm, TEMPLATE, CFG["profiles"])
    deps.update(hunter.worker_deployments(ds, TEMPLATE, CFG["profiles"]))
    by_group = {}
    for d in deps.values():
        by_group.setdefault(d["model_name"], []).append(d)
    assert set(by_group) == {"glm-5-3-flash", "glm-5-3-flash-fast", "deepseek-v41-flash"}
    # GLM worker: both lanes, untouched model id
    assert {d["model_info"]["id"] for d in by_group["glm-5-3-flash"]} == {"i-0aaaaaaaaaaaaaaa1"}
    assert by_group["glm-5-3-flash"][0]["litellm_params"]["model"] == "hosted_vllm/glm-5-3-flash"
    # DeepSeek worker: ONE lane (fast_group None) and the model id rewritten to its own
    # group while keeping the provider prefix -- otherwise vLLM 404s every request.
    assert len(by_group["deepseek-v41-flash"]) == 1
    d = by_group["deepseek-v41-flash"][0]
    assert d["litellm_params"]["model"] == "hosted_vllm/deepseek-v41-flash"
    assert d["litellm_params"]["api_base"] == "http://10.1.0.6:8001/v1"
    assert d["model_info"]["id"] == "i-0bbbbbbbbbbbbbbb2"
    assert d["model_info"]["profile"] == "hopper-deepseek-v41-tp8"
    assert "i-0bbbbbbbbbbbbbbb2-fast" not in deps


def test_reconcile_owns_every_configured_group_not_just_glm():
    ds = W("i-0bbbbbbbbbbbbbbb2", type_="p5.48xlarge", ip="10.1.0.6", profile="hopper-deepseek-v41-tp8")
    # a stale DeepSeek deployment for a worker that is gone must be deleted, which only
    # happens if the ownership check knows about the deepseek group at all.
    current = [{"model_name": "deepseek-v41-flash", "model_info": {"id": "i-0ffffffffffffff9"}}]
    acts = hunter.plan_reconcile([ds], current, TEMPLATE, CFG["profiles"])
    assert ("delete", "i-0ffffffffffffff9", None) in acts
    assert any(a == "add" and i == "i-0bbbbbbbbbbbbbbb2" for a, i, _ in acts)


def test_worker_with_unknown_profile_is_not_registered():
    w = W("i-0ccccccccccccccc3", profile="some-profile-nobody-configured")
    assert hunter.worker_deployments(w, TEMPLATE, CFG["profiles"]) == {}


def test_instance_types_dedupes_across_profiles():
    # three profiles, two instance types: placement scores cost one API call per TYPE
    # and the quota is 10 configurations / 24 h, so asking twice for p5 would halve it.
    assert hunter.instance_types(CFG) == ["g7e.24xlarge", "p5.48xlarge"]
    assert hunter.all_groups(CFG) == {"glm-5-3-flash", "glm-5-3-flash-fast", "deepseek-v41-flash"}


def test_legacy_types_config_is_migrated(tmp_path):
    import yaml
    p = tmp_path / "fleet.yaml"
    p.write_text(yaml.safe_dump({
        "regions": ["ap-northeast-1"],
        "types": {"p5.48xlarge": {"profile": "hopper-fp8-tp8", "capacity_units": 4,
                                  "max_price": 28.0, "max_parallel_requests": 64}}}))
    cfg = hunter.load_config(str(p))
    assert "hopper-fp8-tp8" in cfg["profiles"]
    prof = cfg["profiles"]["hopper-fp8-tp8"]
    assert prof["instance_type"] == "p5.48xlarge" and prof["max_parallel_requests"] == 64
    assert prof["model_group"] == hunter.MODEL_GROUP and prof["fast_group"] == hunter.FAST_GROUP
    assert prof["template_group"] == hunter.MODEL_GROUP


def test_both_profiles_and_legacy_types_is_refused(tmp_path):
    import yaml
    p = tmp_path / "fleet.yaml"
    p.write_text(yaml.safe_dump({
        "regions": ["ap-northeast-1"],
        "types": {"p5.48xlarge": {"profile": "a", "capacity_units": 1, "max_price": 1, "max_parallel_requests": 1}},
        "profiles": {"a": {"instance_type": "p5.48xlarge", "capacity_units": 1, "max_price": 1,
                           "max_parallel_requests": 1, "model_group": "g"}}}))
    with pytest.raises(SystemExit):
        hunter.load_config(str(p))


# --------------------------------------------------------------------- 2026-09-23
# Two defects found while adopting the live worker into hunter management.

def test_cooldown_is_short_when_there_is_nowhere_else_to_route():
    """300 s is right for a fleet and wrong for the single worker this would meet.

    2026-09-17: engine down 7 min, endpoint down 12.6, because every request
    during the weight load hit a 502 and re-armed a 300 s cooldown on the only
    deployment there was.
    """
    assert hunter.cooldown_for(1) == 10
    assert hunter.cooldown_for(0) == 10
    assert hunter.cooldown_for(2) == 300
    assert hunter.cooldown_for(9) == 300


def test_solo_worker_gets_the_short_cooldown_end_to_end():
    w = W("i-0000000000000aaaa")
    profiles = CFG["profiles"]
    out = hunter.worker_deployments(w, TEMPLATE, profiles, fleet_size=1)
    assert out, "expected a deployment"
    for d in out.values():
        assert d["model_info"]["cooldown_time"] == 10
    out2 = hunter.worker_deployments(w, TEMPLATE, profiles, fleet_size=3)
    for d in out2.values():
        assert d["model_info"]["cooldown_time"] == 300


def test_template_blocked_flag_never_reaches_a_worker(tmp_path):
    """The hub entry stays in litellm-config.yaml as the ONLY source of the
    deployment shape, so once workers are registered via /model/new it is marked
    `blocked: true` to stop it taking traffic. Copying that into every worker
    would register the whole fleet and route to none of it."""
    cfg = tmp_path / "litellm-config.yaml"
    cfg.write_text(
        "model_list:\n"
        "  - model_name: deepseek-v41-flash\n"
        "    litellm_params: {model: hosted_vllm/deepseek-v41-flash, api_base: http://x:8001/v1}\n"
        "    model_info: {id: ds-p5-usw1, blocked: true, db_model: false, cooldown_time: 10}\n"
    )
    tmpl = hunter.load_template(str(cfg), {"deepseek-v41-flash"})
    info = tmpl["deepseek-v41-flash"]["model_info"]
    assert "blocked" not in info, "a blocked template would block every worker"
    assert "id" not in info, "a template id would collide across workers"
    assert "db_model" not in info
    assert info["cooldown_time"] == 10, "non-template fields must survive"


# ------------------------------------------------------ 2026-09-23 code review
# Finding 1: "absent from inventory" is not "gone". Inventory covers configured
# regions and glm-fleet-tagged instances only, so a live worker outside that net
# must keep its deployment.

def _ds(id_, region=None, blocked=False):
    info = {"id": id_, "db_model": True, "blocked": blocked}
    if region:
        info["region"] = region
    return {"model_name": "deepseek-v41-flash", "model_info": info}


def test_confirm_deletes_keeps_live_instances_outside_inventory():
    current = [_ds("i-0243e2350f50a670a", "us-east-2"), _ds("i-0deadbeefdeadbeef", "us-east-2"),
               _ds("i-0noregion00000000")]
    actions = [("delete", "i-0243e2350f50a670a", None), ("delete", "i-0deadbeefdeadbeef", None),
               ("delete", "i-0noregion00000000", None), ("add", "i-0new", {"x": 1})]
    states = {("us-east-2", "i-0243e2350f50a670a"): "running",
              ("us-east-2", "i-0deadbeefdeadbeef"): "terminated"}
    kept = hunter.confirm_deletes(actions, current, set(), lambda r, i: states.get((r, i)))
    assert ("delete", "i-0deadbeefdeadbeef", None) in kept, "confirmed gone: delete"
    assert ("delete", "i-0243e2350f50a670a", None) not in kept, "running elsewhere: keep"
    assert ("delete", "i-0noregion00000000", None) not in kept, "no region: cannot confirm, keep"
    assert ("add", "i-0new", {"x": 1}) in kept, "non-delete actions pass through"


def test_confirm_deletes_treats_failed_lookup_and_stopped_as_alive():
    current = [_ds("i-0aaaa", "us-east-2"), _ds("i-0bbbb", "us-east-2")]
    actions = [("delete", "i-0aaaa", None), ("delete", "i-0bbbb", None)]
    states = {("us-east-2", "i-0aaaa"): None,          # AccessDenied, throttled, ...
              ("us-east-2", "i-0bbbb"): "stopped"}      # persistent spot, comes back
    assert hunter.confirm_deletes(actions, current, set(), lambda r, i: states[(r, i)]) == []


def test_confirm_deletes_trusts_inventory_and_strips_fast_suffix():
    current = [_ds("i-0cccc-fast", "ap-northeast-1")]
    actions = [("delete", "i-0cccc", None), ("delete", "i-0cccc-fast", None)]
    def lookup(r, i):
        raise AssertionError("an inventoried instance must not be looked up again")
    assert hunter.confirm_deletes(actions, current, {"i-0cccc"}, lookup) == actions


def test_tick_does_not_delete_the_live_worker_outside_inventory(tmp_path):
    """The reproduction from the review, against the real tick: the live worker's
    deployment lives in us-east-2, which no configured region covers. Before the
    fix the first tick deleted it and the endpoint had nothing left to route to."""
    live = _ds("i-0243e2350f50a670a", "us-east-2")
    gone = _ds("i-0f0f0f0f0f0f0f0f9", "ap-northeast-1")   # tokyo fake: not found
    ll = FakeLiteLLM(current=[live, gone])
    h, tokyo, us = make_env(litellm=ll, tmp=tmp_path)
    h.tick()
    assert ("delete", "i-0f0f0f0f0f0f0f0f9") in ll.calls
    assert ("delete", "i-0243e2350f50a670a") not in ll.calls
