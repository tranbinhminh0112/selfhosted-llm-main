"""v12: serialize cudaHostRegister across TP ranks, and make its failure
genuinely non-fatal.

DIAGNOSIS (measured on this box):
  All four TP ranks mmap ONE shared /dev/shm region and each calls
  cudaHostRegister() on the WHOLE region. The driver services that with a
  single get_user_pages(FOLL_LONGTERM). This host has ~65 GiB of MIGRATE_CMA
  pageblocks (33,100 in ZONE_Normal per /proc/pagetypeinfo, while
  /proc/meminfo claims CmaTotal: 0). FOLL_LONGTERM cannot pin a shmem folio
  sitting in CMA, so the kernel must migrate it first. When four ranks pin the
  SAME folios concurrently, those migrations fail (pgmigrate_fail went
  0 -> 23,753 -> 1,029,436 as 0 -> 2 -> 3 ranks failed), gup returns short, and
  the driver unpins everything and returns cudaErrorInvalidValue.

  There is NO size ceiling: a SINGLE process registered 256 GiB successfully.
  Failures are per-rank and partial -- even failing runs had 1-2 ranks succeed,
  which no hard limit could produce. Concurrency is the trigger.

FIX 1 -- serialize. An flock around the registration lets one rank migrate and
pin a given folio to completion before the next rank touches it. Registration
is ~0.14 s/GiB, so four ranks over a 256 GiB region serialize to a few minutes
of one-time startup cost.

FIX 2 -- actually honour the "non-fatal" contract. The existing code only LOGS
on failure, but torch's cudaHostRegister uses C10_CUDA_ERROR_HANDLED: the error
code is left in the thread's last-error slot and is then raised by the next
unrelated CUDA call (observed: torch.randint in deep_gemm_warmup.py, ~8 s later,
as "CUDA error: invalid argument"). Draining it with cudaGetLastError() clears
the slot -- verified standalone -- so a failed pin degrades to unpinned DMA as
intended instead of killing the worker.
"""

from pathlib import Path

p = Path(
    "/usr/local/lib/python3.12/dist-packages/vllm/v1/kv_offload/cpu/gpu_worker.py"
)
s = p.read_text()

old = '''    rank = region.rank

    base_ptr = region._base.data_ptr()
    result = torch.cuda.cudart().cudaHostRegister(base_ptr, region.total_size_bytes, 0)
    if result.value != 0:
        logger.warning(
            "cudaHostRegister failed for rank=%d (code=%d) — "
            "transfers will still work but may be slower (unpinned DMA)",
            rank,
            result,
        )
'''

new = '''    rank = region.rank

    base_ptr = region._base.data_ptr()

    # Serialize registration across TP ranks. All ranks register the SAME
    # shared region; concurrent FOLL_LONGTERM pins of the same CMA-backed
    # shmem folios make migration fail and gup return short, which the driver
    # reports as cudaErrorInvalidValue. One-at-a-time avoids the collision.
    # Lock lives beside the region so it is per-engine, and is opened O_CREAT
    # so whichever rank arrives first wins.
    import errno as _errno
    import fcntl as _fcntl
    import os as _os

    _lock_path = f"{region.mmap_path}.pinlock"
    _lock_fd = None
    try:
        _lock_fd = _os.open(_lock_path, _os.O_CREAT | _os.O_RDWR, 0o600)
        _fcntl.flock(_lock_fd, _fcntl.LOCK_EX)
    except OSError as e:
        # Never let lock trouble block startup; fall back to unserialized.
        logger.warning(
            "cudaHostRegister: could not take pin lock %s (%s); "
            "registering without serialization",
            _lock_path,
            _errno.errorcode.get(e.errno, e.errno),
        )
        if _lock_fd is not None:
            try:
                _os.close(_lock_fd)
            except OSError:
                pass
            _lock_fd = None

    try:
        result = torch.cuda.cudart().cudaHostRegister(
            base_ptr, region.total_size_bytes, 0
        )
    finally:
        if _lock_fd is not None:
            try:
                _fcntl.flock(_lock_fd, _fcntl.LOCK_UN)
                _os.close(_lock_fd)
            except OSError:
                pass

    if result.value != 0:
        # Drain the error torch parked in this thread's last-error slot.
        # Without this it surfaces later from an unrelated CUDA call and kills
        # the worker, defeating the "may be slower (unpinned DMA)" contract
        # this branch promises.
        try:
            _stale = torch.cuda.cudart().cudaGetLastError()
            logger.warning(
                "cudaHostRegister failed for rank=%d (code=%d); cleared stale "
                "CUDA error (code=%d). Continuing with unpinned DMA -- KV "
                "offload transfers will be slower but correct.",
                rank,
                result,
                getattr(_stale, "value", _stale),
            )
        except Exception:  # noqa: BLE001 - never fail startup while degrading
            logger.warning(
                "cudaHostRegister failed for rank=%d (code=%d) — "
                "transfers will still work but may be slower (unpinned DMA)",
                rank,
                result,
            )
'''

if s.count(old) != 1:
    raise SystemExit(f"v12: anchor matched {s.count(old)} times (expected 1); refusing")

p.write_text(s.replace(old, new))
print("v12: cudaHostRegister serialized across ranks + stale error drained")
