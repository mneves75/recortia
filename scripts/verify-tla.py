#!/usr/bin/env python3
"""Check every TLA+ spec in specs/tla with the Everystate release pinned in TOOLCHAIN.json.

A spec can name defects its properties must catch, one per line:

    \\* BUG frameCancelsStep breaks NeverStalls

Each is checked again with `CONSTANT Bugs = {}` replaced by that defect, and passes only when the
named property fails: a property nothing can break proves nothing.

The Swift side is the tests that call SpecTrace: they drive the Swift code and check that the same
specs allow every step it takes, in every run of scripts/test-packages.sh.

Usage: scripts/verify-tla.py [spec names...]   (default: every spec)
"""

import json
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TIMEOUT_SECONDS = 600
BUG = re.compile(r"^\\\* BUG (\w+) breaks (\w+)$", re.MULTILINE)
NO_BUGS = "CONSTANT Bugs = {}\n"


def checking(settings: str, name: str) -> str:
    """`settings` with only `name` to check. With more, whichever fails first would be reported."""
    start = re.search(r"^(INVARIANT|PROPERT)|\Z", settings, re.MULTILINE).start()
    invariants = settings[start:].split("PROPERT")[0].split()
    return f"{settings[:start]}{'INVARIANT' if name in invariants else 'PROPERTY'} {name}\n"


def run(everystate: str, spec: Path, config: Path) -> tuple[dict, str]:
    """The checker's report, and everything it printed."""
    result = subprocess.run(
        [everystate, "-json", "-config", config, spec], capture_output=True, text=True, timeout=TIMEOUT_SECONDS
    )
    try:
        report = json.loads(result.stdout)
    except json.JSONDecodeError:
        report = {}
    if report.get("status") == "ok" and result.returncode != 0:
        report = {}
    return report, f"exit {result.returncode}\n{result.stdout}{result.stderr}"


def check(everystate: str, spec: Path, directory: Path) -> tuple[bool, str]:
    """Whether the whole state space holds and every planted defect is caught, and what to print."""
    config = spec.with_suffix(".cfg")
    report, output = run(everystate, spec, config)
    if report.get("status") != "ok" or not report.get("distinct"):
        return False, f"FAIL {spec.stem}: {output}"
    settings = config.read_text()
    bugs = BUG.findall(spec.read_text())
    if bool(bugs) != (NO_BUGS in settings) or len(bugs) != spec.read_text().count("\\* BUG "):
        return False, f"FAIL {spec.stem}: BUG lines and `{NO_BUGS.strip()}` do not match"
    for bug, broken in bugs:
        planted = directory / f"{spec.stem}-{bug}.cfg"
        planted.write_text(checking(settings, broken).replace(NO_BUGS, f'CONSTANT Bugs = {{"{bug}"}}\n'))
        found, output = run(everystate, spec, planted)
        if found.get("name") != broken or broken not in settings.split():
            return False, f"FAIL {spec.stem}: {bug} does not break {broken}: {output}"
    caught = f", catches {len(bugs)} planted bugs" if bugs else ""
    return True, f"PASS {spec.stem}: {report['distinct']} states, depth {report.get('depth')}{caught}"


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
            results = list(pool.map(lambda spec: check(everystate, spec, Path(directory)), chosen))
    for _, line in results:
        print(line)
    failed = sum(not passed for passed, _ in results)
    print(f"verify-tla: {len(results) - failed} of {len(results)} specs pass")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
