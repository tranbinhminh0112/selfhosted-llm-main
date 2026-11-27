"""Exercise the patched _apply_current_save_block_ids against stubs.

Run INSIDE the vLLM container (it imports vllm):
    docker cp <dir> vllm_glm53:/tmp/p && \
      docker exec vllm_glm53 python3 /tmp/p/test_mooncake_store_block_table.py

Proves the three paths the patch adds: snapshot present, request missing from the
snapshot, and no snapshot at all. The upstream file raises AssertionError on the
last two, which is fatal to EngineCore.
"""
import importlib.util
import pathlib
import sys
from importlib.machinery import SourceFileLoader

HERE = pathlib.Path(__file__).resolve().parent


def load(name, path):
    # SourceFileLoader explicitly: the .orig extension has no registered loader,
    # so spec_from_file_location alone returns a spec with loader=None.
    spec = importlib.util.spec_from_file_location(name, path, loader=SourceFileLoader(name, str(path)))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class ReqMetaStub:
    def __init__(self, req_id, can_save=True):
        self.req_id = req_id
        self.can_save = can_save
        self.block_ids = ("STALE-MIRROR",)
        self.boundary_state_offloads = [(0, 7, 128)]


class MetaStub:
    def __init__(self, requests):
        self.requests = requests


class BlockStateStub:
    def __init__(self, block_ids):
        self.block_ids = block_ids


class SchedOutStub:
    def __init__(self, block_state):
        self.kv_connector_block_state = block_state


def check(label, cond):
    assert cond, f"FAILED: {label}"
    print(f"  ok  {label}")


patched = load("patched_mooncake_sched", HERE / "mooncake_store_scheduler.py")
orig = load("orig_mooncake_sched", HERE / "mooncake_store_scheduler.py.orig")
fn = patched.MooncakeStoreScheduler._apply_current_save_block_ids
fn_orig = orig.MooncakeStoreScheduler._apply_current_save_block_ids

print("snapshot present -- unchanged behaviour")
m = ReqMetaStub("req-a")
meta = MetaStub([m])
fn(None, meta, SchedOutStub(BlockStateStub({"req-a": ([1, 2, 3],)})))
check("block_ids replaced with the core's current table", m.block_ids == ([1, 2, 3],))
check("save still enabled", m.can_save is True)
check("boundary offloads preserved", m.boundary_state_offloads == [(0, 7, 128)])

print("request absent from the snapshot -- the 2026-09-17 crash")
m = ReqMetaStub("req-b")
try:
    fn_orig(None, MetaStub([m]), SchedOutStub(BlockStateStub({})))
    raise SystemExit("FAILED: the .orig should have asserted")
except AssertionError as e:
    check(f"upstream asserts (engine-fatal): {str(e)[:48]}...", "Missing current block table" in str(e))
m = ReqMetaStub("req-b")
fn(None, MetaStub([m]), SchedOutStub(BlockStateStub({})))
check("patched does not raise", True)
check("save dropped", m.can_save is False)
check("boundary offloads dropped with it", m.boundary_state_offloads is None)
check("stale mirror NOT used as a fallback", m.block_ids == ("STALE-MIRROR",))

print("no snapshot at all")
m = ReqMetaStub("req-c")
try:
    fn_orig(None, MetaStub([m]), SchedOutStub(None))
    raise SystemExit("FAILED: the .orig should have asserted")
except AssertionError:
    check("upstream asserts", True)
m = ReqMetaStub("req-c")
fn(None, MetaStub([m]), SchedOutStub(None))
check("patched does not raise", True)
check("save dropped", m.can_save is False)

print("mixed batch -- one good, one missing")
good, bad = ReqMetaStub("g"), ReqMetaStub("b")
fn(None, MetaStub([good, bad]), SchedOutStub(BlockStateStub({"g": ([9],)})))
check("good request still saves", good.can_save is True and good.block_ids == ([9],))
check("only the missing one is dropped", bad.can_save is False)

print("nothing to save -- early return, snapshot never touched")
nosave = ReqMetaStub("n", can_save=False)
fn(None, MetaStub([nosave]), SchedOutStub(None))
check("no exception, meta untouched", nosave.block_ids == ("STALE-MIRROR",))

print(f"\ndrop counters: {patched._DROPPED_SAVES}")
print("all assertions passed")
