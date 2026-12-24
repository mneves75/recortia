#!/usr/bin/env python3
"""Check every TLA+ spec in specs/tla with the Everystate release pinned in TOOLCHAIN.json.

The Swift side is StateMachineConformanceTests: it replays the real state machines against the same
specs, in every run of scripts/test-packages.sh.

Usage: scripts/verify-tla.py [spec names...]   (default: every spec)
"""

import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TIMEOUT_SECONDS = 600


def check(everystate: str, spec: Path) -> tuple[bool, str]:
    """Whether the whole state space was searched without a violation, and what to print."""
    result = subprocess.run(
        [everystate, "-json", "-config", spec.with_suffix(".cfg"), spec],
        capture_output=True, text=True, timeout=TIMEOUT_SECONDS,
    )
    try:
        report = json.loads(result.stdout)
    except json.JSONDecodeError:
        report = {}
    if result.returncode == 0 and report.get("status") == "ok" and report.get("distinct", 0) > 0:
        return True, f"PASS {spec.stem}: {report['distinct']} states, depth {report.get('depth')}"
    return False, f"FAIL {spec.stem} (exit {result.returncode})\n{result.stdout}{result.stderr}"


def main(names: list[str]) -> int:
    specs = sorted((ROOT / "specs/tla").glob("*.tla"))
    unknown = set(names) - {spec.stem for spec in specs}
    if unknown or not specs:
        print(f"verify-tla: no such spec: {', '.join(sorted(unknown)) or 'specs/tla is empty'}", file=sys.stderr)
        return 1
    chosen = [spec for spec in specs if not names or spec.stem in names]
    with tempfile.TemporaryDirectory() as directory:
        everystate = subprocess.run(
            [ROOT / "scripts/pinned-tool.sh", "everystate", directory],
            check=True, stdout=subprocess.PIPE, text=True,
        ).stdout.strip()
        with ThreadPoolExecutor(max(1, (os.cpu_count() or 2) // 2)) as pool:
            results = list(pool.map(lambda spec: check(everystate, spec), chosen))
    for _, line in results:
        print(line)
    failed = sum(not passed for passed, _ in results)
    print(f"verify-tla: {len(results) - failed} of {len(results)} specs pass")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
