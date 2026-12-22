#!/usr/bin/env python3
"""Verify Recortia's TLA+ specifications using everystate (if installed) or TLC."""

from __future__ import annotations

import argparse
import hashlib
import json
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
SUBPROCESS_TIMEOUT_SECONDS = 120
BUILD_TIMEOUT_SECONDS = 1200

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


def parse_tlc_stats(output: str) -> tuple[int | None, int | None, int | None]:
    matches = STATS_RE.findall(output)
    generated = int(matches[-1][0].replace(",", "")) if matches else None
    distinct = int(matches[-1][1].replace(",", "")) if matches else None
    depth_match = DEPTH_RE.search(output)
    depth = int(depth_match.group(1)) if depth_match else None
    return generated, distinct, depth


def _is_strict_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def parse_everystate_result(output: str) -> tuple[bool, int | None, int | None, int | None]:
    events: list[dict[str, object]] = []
    for line in output.splitlines():
        stripped = line.strip()
        if not stripped.startswith("{"):
            continue
        try:
            payload = json.loads(stripped)
        except json.JSONDecodeError:
            continue
        if isinstance(payload, dict):
            events.append(payload)

    if not events:
        return False, None, None, None

    # Fail closed if any event reports an error or non-passing terminal state.
    for payload in events:
        status = str(payload.get("status", "")).lower()
        if status in ("fail", "failed", "error", "violation", "deadlock", "timeout"):
            return False, None, None, None
        if payload.get("error") not in (None, False, ""):
            return False, None, None, None

    # Require the final JSON event to be an unambiguous terminal success with positive integers.
    for ev in events:
        ev_status = str(ev.get("status", "")).lower()
        if ev_status in {"error", "violation", "counterexample", "failed"}:
            return False, None, None, None
        if ev.get("error"):
            return False, None, None, None

    final = events[-1]
    status = str(final.get("status", "")).lower()
    generated = final.get("generated")
    distinct = final.get("distinct")
    depth = final.get("depth")
    if (
        status in ("ok", "pass", "passed", "success")
        and _is_strict_int(generated)
        and _is_strict_int(distinct)
        and generated > 0
        and distinct > 0
    ):
        strict_depth = depth if _is_strict_int(depth) and depth >= 0 else None
        return True, generated, distinct, strict_depth
    return False, None, None, None


def run_everystate(binary: str, tla_path: Path, cfg_path: Path) -> tuple[int, str]:
    cmd = [binary, "-json", "-config", str(cfg_path), str(tla_path)]
    try:
        proc = subprocess.run(
            cmd, cwd=ROOT, capture_output=True, text=True, timeout=SUBPROCESS_TIMEOUT_SECONDS
        )
        return proc.returncode, proc.stdout + proc.stderr
    except subprocess.TimeoutExpired as exc:
        return 124, f"timeout after {SUBPROCESS_TIMEOUT_SECONDS}s: {exc}"


def parse_everystate_conform_result(output: str) -> tuple[bool, int | None, int | None, int | None]:
    events: list[dict[str, object]] = []
    for line in output.splitlines():
        stripped = line.strip()
        if not stripped.startswith("{"):
            continue
        try:
            payload = json.loads(stripped)
        except json.JSONDecodeError:
            continue
        if isinstance(payload, dict):
            events.append(payload)

    if not events:
        return False, None, None, None

    for ev in events:
        ev_status = str(ev.get("status", "")).lower()
        if ev_status in {"error", "violation", "counterexample", "failed"}:
            return False, None, None, None
        if ev.get("error"):
            return False, None, None, None

    final = events[-1]
    status = str(final.get("status", "")).lower()
    observations = final.get("observations")
    matched = final.get("matched")
    ignored = final.get("ignored")
    candidates = final.get("candidates")
    if (
        status == "conforms"
        and _is_strict_int(observations)
        and _is_strict_int(matched)
        and _is_strict_int(ignored)
        and _is_strict_int(candidates)
        and observations > 0
        and matched == observations
        and ignored == 0
        and candidates > 0
    ):
        return True, observations, matched, candidates
    return False, None, None, None


def run_everystate_conform(
    binary: str, tla_path: Path, cfg_path: Path, trace_path: Path
) -> tuple[int, str]:
    cmd = [
        binary,
        "conform",
        "-json",
        "-config",
        str(cfg_path),
        "-trace",
        str(trace_path),
        str(tla_path),
    ]
    try:
        proc = subprocess.run(
            cmd, cwd=ROOT, capture_output=True, text=True, timeout=SUBPROCESS_TIMEOUT_SECONDS
        )
        return proc.returncode, proc.stdout + proc.stderr
    except subprocess.TimeoutExpired as exc:
        return 124, f"timeout after {SUBPROCESS_TIMEOUT_SECONDS}s: {exc}"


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
    try:
        proc = subprocess.run(
            cmd, cwd=ROOT, capture_output=True, text=True, timeout=SUBPROCESS_TIMEOUT_SECONDS
        )
        return proc.returncode, proc.stdout + proc.stderr
    except subprocess.TimeoutExpired as exc:
        return 124, f"timeout after {SUBPROCESS_TIMEOUT_SECONDS}s: {exc}"


def generate_swift_traces(trace_dir: Path) -> tuple[int, str]:
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    env["RECORTIA_TLA_TRACE_DIR"] = str(trace_dir)
    package = ["--force-resolved-versions", "--package-path", "Packages/RecortiaKit"]
    # Built on its own: after a clean checkout the build alone can pass the limit for the traces.
    steps = [
        (["xcrun", "swift", "build", "--build-tests", *package], BUILD_TIMEOUT_SECONDS),
        (
            ["xcrun", "swift", "test", "--skip-build", *package, "--filter", "StateMachineConformanceTests"],
            SUBPROCESS_TIMEOUT_SECONDS,
        ),
    ]
    for cmd, limit in steps:
        try:
            proc = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=limit)
        except subprocess.TimeoutExpired as exc:
            return 124, f"timeout after {limit}s: {exc}"
        if proc.returncode != 0:
            break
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
    parser.add_argument(
        "--conform",
        action="store_true",
        help="Verify Swift state machine execution traces against TLA+ specs via everystate conform",
    )
    parser.add_argument(
        "--trace-dir",
        type=Path,
        default=None,
        help="Directory containing <Spec>.jsonl traces for --conform (otherwise generated via swift test)",
    )
    args = parser.parse_args()

    if not TLA_DIR.is_dir():
        print(f"error: TLA+ directory not found: {TLA_DIR}", file=sys.stderr)
        return 1

    if args.specs:
        for name in args.specs:
            if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
                print(f"error: invalid spec name: {name}", file=sys.stderr)
                return 1
        tla_files = [TLA_DIR / f"{name}.tla" for name in args.specs]
    else:
        tla_files = sorted(TLA_DIR.glob("*.tla"))

    if not tla_files:
        print(f"error: no .tla files found in {TLA_DIR}", file=sys.stderr)
        return 1

    everystate_bin = None if args.tlc else find_everystate()
    java_bin = find_java()
    jar_path = find_tla2tools_jar()

    if args.conform:
        conform_bin = find_everystate()
        if conform_bin is None:
            print("error: everystate is required for --conform", file=sys.stderr)
            return 1
    elif everystate_bin is None and (java_bin is None or jar_path is None):
        print(
            "error: neither everystate nor (java + tla2tools.jar) is available",
            file=sys.stderr,
        )
        return 1

    head = subprocess.run(
        ["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True
    ).stdout.strip() or "unknown"

    if args.conform:
        assert conform_bin is not None
        print(f"Using TLA+ trace conformance: {conform_bin} (commit={head})")
        failures = 0
        with tempfile.TemporaryDirectory(prefix="recortia-tla-traces-") as tmpdir:
            trace_dir = args.trace_dir if args.trace_dir is not None else Path(tmpdir)
            if args.trace_dir is None:
                code, output = generate_swift_traces(trace_dir)
                if code != 0:
                    print(f"FAIL trace generation (exit={code}):", file=sys.stderr)
                    print(output, file=sys.stderr)
                    return 1
            trace_files = sorted(trace_dir.glob("*.jsonl"))
            if args.specs:
                wanted = set(args.specs)
                trace_files = [p for p in trace_files if p.stem.split("__", 1)[0] in wanted]
            if not trace_files:
                print(f"error: no .jsonl trace files found in {trace_dir}", file=sys.stderr)
                return 1
            for trace_path in trace_files:
                spec_name = trace_path.stem.split("__", 1)[0]
                tla_path = TLA_DIR / f"{spec_name}.tla"
                cfg_path = TLA_DIR / f"{spec_name}.cfg"
                if not tla_path.is_file() or not cfg_path.is_file():
                    print(f"FAIL CONFORM {trace_path.stem}: missing spec/cfg", file=sys.stderr)
                    failures += 1
                    continue
                started = time.monotonic()
                code, output = run_everystate_conform(conform_bin, tla_path, cfg_path, trace_path)
                ok, observations, matched, candidates = parse_everystate_conform_result(output)
                elapsed = time.monotonic() - started
                if code == 0 and ok:
                    print(
                        f"CONFORM {trace_path.stem}: observations={observations} matched={matched} candidates={candidates} ({elapsed:.2f}s)"
                    )
                else:
                    failures += 1
                    print(f"FAIL CONFORM {trace_path.stem} (exit={code}, {elapsed:.2f}s):", file=sys.stderr)
                    print(output, file=sys.stderr)
        return 1 if failures else 0

    backend = f"everystate ({everystate_bin})" if everystate_bin else f"TLC ({jar_path})"
    print(f"Using TLA+ checker: {backend} (commit={head})")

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

            spec_sha = hashlib.sha256(tla_path.read_bytes() + cfg_path.read_bytes()).hexdigest()[:12]
            started = time.monotonic()
            if everystate_bin:
                code, output = run_everystate(everystate_bin, tla_path, cfg_path)
                verified, generated, distinct, depth = parse_everystate_result(output)
                ok = code == 0 and verified
            else:
                assert java_bin is not None and jar_path is not None
                metadir = tmp_root / tla_path.stem
                metadir.mkdir(parents=True, exist_ok=True)
                code, output = run_tlc(java_bin, jar_path, tla_path, cfg_path, metadir)
                generated, distinct, depth = parse_tlc_stats(output)
                ok = (
                    code == 0
                    and "Model checking completed. No error has been found." in output
                    and generated is not None
                    and distinct is not None
                    and generated > 0
                    and distinct > 0
                )
            elapsed = time.monotonic() - started

            if ok:
                print(
                    f"PASS {tla_path.stem} [{spec_sha}]: generated={generated} distinct={distinct} depth={depth} ({elapsed:.2f}s)"
                )
            else:
                failures += 1
                print(f"FAIL {tla_path.stem} [{spec_sha}] (exit={code}, {elapsed:.2f}s):", file=sys.stderr)
                print(output, file=sys.stderr)

    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
