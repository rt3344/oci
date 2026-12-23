#!/usr/bin/env python3
"""R4009: run independent unittest methods across a small subprocess pool.

The snapshot end-to-end tests build isolated temp dirs/HOMEs and drive real
git/CLI subprocesses, so test methods do not share mutable state. Running one
method per subprocess keeps the normal `python -m unittest -v` isolation and
per-test output while using the runner's cores instead of waiting serially.
Set SNAPSHOT_TEST_JOBS to override the worker count.
"""

from __future__ import annotations

import concurrent.futures
import os
import subprocess
import sys
import tempfile
import time
import unittest


def _flatten(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from _flatten(item)
        else:
            yield item


def _run_one(test_id: str):
    try:
        with tempfile.TemporaryDirectory(prefix="snap-par-") as td:
            env = os.environ.copy()
            # R4009: tests that build snapshots use Config.from_env(), whose
            # state dir defaults to the shared /tmp/opencode/snapshot. Give each
            # parallel method its own state dir so same-tag builds cannot race.
            env["SNAPSHOT_STATE_DIR"] = os.path.join(td, "state")
            proc = subprocess.run(
                [sys.executable, "-S", "-m", "unittest", "-v", test_id],
                capture_output=True,
                text=True,
                timeout=240,
                env=env,
            )
        return test_id, proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return test_id, 124, "", f"TIMEOUT after 240s: {test_id}\n"
    except Exception as exc:  # noqa: BLE001 - surface runner errors as failures
        return test_id, 1, "", f"runner error for {test_id}: {exc}\n"


def main(argv: list[str]) -> int:
    names = argv[1:]
    if not names:
        print("usage: run_parallel.py <unittest-module> [...]", file=sys.stderr)
        return 2
    suite = unittest.defaultTestLoader.loadTestsFromNames(names)
    tests = list(_flatten(suite))
    if not tests:
        print("Ran 0 tests: no test methods discovered", file=sys.stderr)
        return 1
    ids = [test.id() for test in tests]
    raw_jobs = os.environ.get("SNAPSHOT_TEST_JOBS", "")
    try:
        jobs = int(raw_jobs)
    except ValueError:
        jobs = 0
    if jobs <= 0:
        jobs = min(4, os.cpu_count() or 1)
    jobs = max(1, min(jobs, len(ids)))
    started = time.monotonic()
    results = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = {pool.submit(_run_one, tid): tid for tid in ids}
        for fut in concurrent.futures.as_completed(futures):
            results[futures[fut]] = fut.result()
    failures = 0
    for tid in ids:
        _, rc, out, err = results[tid]
        if out:
            sys.stdout.write(out if out.endswith("\n") else out + "\n")
        if err:
            sys.stderr.write(err if err.endswith("\n") else err + "\n")
        if rc != 0:
            failures += 1
    elapsed = time.monotonic() - started
    print(
        f"Ran {len(ids)} tests in {elapsed:.3f}s "
        f"(jobs={jobs}, failures={failures})"
    )
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
