#!/usr/bin/env python3
"""Verify Recortia's TLA+ specifications using everystate (if installed) or TLC."""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DEFAULT_TLA2TOOLS_JAR = Path.home() / ".cache" / "tlaplus" / "tla2tools.jar"
ROOT = Path(__file__).resolve().parent.parent
TLA_DIR = ROOT / "specs" / "tla"

STATS_RE = re.compile(
    r"(\d[\d,]*)\s+states generated,\s+(\d[\d,]*)\s+distinct states found",
)
DEPTH_RE = re.compile(r"The depth of the complete state graph search is (\d+)\.")


def find_everystate() -> str | None:
    explicit = os.environ.get("EVERYSTATE_BIN")
    if explicit:
        return explicit
    return shutil.which("everystate")


def find_java() -> str | None:
    return shutil.which("java") or (
        "/opt/homebrew/bin/java" if Path("/opt/homebrew/bin/java").exists() else None
    )


def find_tla2tools_jar() -> Path | None:
    explicit = os.environ.get("TLA2TOOLS_JAR")
    if explicit:
        path = Path(explicit)
        return path if path.is_file() else None
    return DEFAULT_TLA2TOOLS_JAR if DEFAULT_TLA2TOOLS_JAR.is_file() else None


def parse_tlc_stats(output: str) -> tuple[str, str, str]:
    matches = STATS_RE.findall(output)
    generated, distinct = matches[-1] if matches else ("?", "?")
    depth_match = DEPTH_RE.search(output)
    depth = depth_match.group(1) if depth_match else "?"
    return generated.replace(",", ""), distinct.replace(",", ""), depth


def run_everystate(binary: str, tla_path: Path, cfg_path: Path) -> tuple[int, str]:
    cmd = [binary, "check", str(tla_path), "--config", str(cfg_path)]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    return proc.returncode, proc.stdout + proc.stderr


def run_tlc(
    java_bin: str, jar_path: Path, tla_path: Path, cfg_path: Path, metadir: Path
) -> tuple[int, str]:
    cmd = [
        java_bin,
        "-XX:+UseParallelGC",
        "-cp",
        str(jar_path),
        "tlc2.TLC",
        "-workers",
        "auto",
        "-cleanup",
        "-metadir",
        str(metadir),
        "-config",
        str(cfg_path),
        str(tla_path),
    ]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    return proc.returncode, proc.stdout + proc.stderr


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "specs",
        nargs="*",
        help="Optional spec names (without .tla) to verify; defaults to all specs in specs/tla/",
    )
    parser.add_argument(
        "--tlc",
        action="store_true",
        help="Force TLC via tla2tools.jar even if everystate is present",
    )
    args = parser.parse_args()

    if not TLA_DIR.is_dir():
        print(f"error: TLA+ directory not found: {TLA_DIR}", file=sys.stderr)
        return 1

    if args.specs:
        tla_files = [TLA_DIR / f"{name}.tla" for name in args.specs]
    else:
        tla_files = sorted(TLA_DIR.glob("*.tla"))

    if not tla_files:
        print(f"error: no .tla files found in {TLA_DIR}", file=sys.stderr)
        return 1

    everystate_bin = None if args.tlc else find_everystate()
    java_bin = find_java()
    jar_path = find_tla2tools_jar()

    if everystate_bin is None and (java_bin is None or jar_path is None):
        print(
            "error: neither everystate nor (java + tla2tools.jar) is available",
            file=sys.stderr,
        )
        return 1

    backend = f"everystate ({everystate_bin})" if everystate_bin else f"TLC ({jar_path})"
    print(f"Using TLA+ checker: {backend}")

    failures = 0
    with tempfile.TemporaryDirectory(prefix="recortia-tla-") as tmpdir:
        tmp_root = Path(tmpdir)
        for tla_path in tla_files:
            cfg_path = tla_path.with_suffix(".cfg")
            if not tla_path.is_file():
                print(f"FAIL {tla_path.stem}: missing {tla_path}", file=sys.stderr)
                failures += 1
                continue
            if not cfg_path.is_file():
                print(f"FAIL {tla_path.stem}: missing {cfg_path}", file=sys.stderr)
                failures += 1
                continue

            started = time.monotonic()
            if everystate_bin:
                code, output = run_everystate(everystate_bin, tla_path, cfg_path)
            else:
                assert java_bin is not None and jar_path is not None
                metadir = tmp_root / tla_path.stem
                metadir.mkdir(parents=True, exist_ok=True)
                code, output = run_tlc(java_bin, jar_path, tla_path, cfg_path, metadir)
            elapsed = time.monotonic() - started

            ok = code == 0 and (
                everystate_bin is not None
                or "Model checking completed. No error has been found." in output
            )
            generated, distinct, depth = parse_tlc_stats(output)
            if ok:
                print(
                    f"PASS {tla_path.stem}: generated={generated} distinct={distinct} depth={depth} ({elapsed:.2f}s)"
                )
            else:
                failures += 1
                print(f"FAIL {tla_path.stem} (exit={code}, {elapsed:.2f}s):", file=sys.stderr)
                print(output, file=sys.stderr)

    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
