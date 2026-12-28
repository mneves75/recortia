#!/usr/bin/env python3
"""Run every scripts/test-*.py at once and fail if one fails. A new test file needs no registration."""

import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def run(test: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, test], cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def main() -> int:
    if len(sys.argv) > 1:
        print("script tests: run-script-tests.py takes no arguments", file=sys.stderr)
        return 2
    tests = sorted((ROOT / "scripts").glob("test-*.py"))
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        results = list(zip(tests, pool.map(run, tests)))
    for test, result in results:
        print(f"== {test.name}\n{result.stdout}", end="")
    failed = [test.name for test, result in results if result.returncode != 0]
    print(f"script tests: {len(tests) - len(failed)} of {len(tests)} pass", *failed)
    return 1 if failed or not tests else 0


if __name__ == "__main__":
    raise SystemExit(main())
