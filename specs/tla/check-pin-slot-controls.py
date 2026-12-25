#!/usr/bin/env python3
"""Require TLC counterexamples for deliberately broken PinSlot transitions."""

import re
import runpy
import tempfile
from pathlib import Path


SPEC_DIR = Path(__file__).resolve().parent
CONTROLS = (
    (
        "overbook renders",
        "    /\\ HasFreeSlot\n    /\\ reservations'",
        "    /\\ reservations'",
        "INVARIANT SlotLimit",
    ),
    (
        "exceed pixel budget",
        "    /\\ Pixels(live \\cup {nextID}) <= PixelBudget\n",
        "",
        "INVARIANT RetainedPixelLimit",
    ),
    (
        "drop reservations on Close All",
        "    /\\ RemovePins(live)\n    /\\ UNCHANGED <<reservations, nextID,",
        "    /\\ RemovePins(live)\n"
        "    /\\ reservations' = [w \\in Workers |-> NoReservation]\n"
        "    /\\ UNCHANGED <<nextID,",
        "PROPERTY CloseAllKeepsReservations",
    ),
    (
        "commit an old render",
        "imageUsable /\\ reservations[w] = generation /\\ CanRetain",
        "imageUsable /\\ CanRetain",
        "PROPERTY OnlyCurrentRenderCommits",
    ),
    (
        "reopen a removed pin",
        "ELSE IF ~reopenCanceled /\\ reopenTicket[1] \\in live /\\ reopenTicket[2] = generation",
        "ELSE IF ~reopenCanceled /\\ reopenTicket[2] = generation",
        "PROPERTY RegistrationResolvesWithCurrentTicket",
    ),
    (
        "reopen after cancellation",
        "ELSE IF ~reopenCanceled /\\ reopenTicket[1] \\in live",
        "ELSE IF reopenTicket[1] \\in live",
        "PROPERTY RegistrationResolvesWithCurrentTicket",
    ),
    (
        "reject a valid reopen",
        'THEN "opened" ELSE "released"\n    /\\ UNCHANGED',
        'THEN "released" ELSE "released"\n    /\\ UNCHANGED',
        "PROPERTY RegistrationResolvesWithCurrentTicket",
    ),
    (
        "allow click-through at normal level",
        "IF enabled /\\ p \\in onTop THEN clickThrough",
        "IF enabled THEN clickThrough",
        "INVARIANT ClickThroughRequiresOnTop",
    ),
)


def main() -> int:
    verifier = runpy.run_path(str(SPEC_DIR.parents[1] / "scripts" / "verify-tla.py"))
    java = verifier["find_java"]()
    jar = verifier["find_tla2tools_jar"]()
    if java is None or jar is None:
        raise SystemExit("Controls require java and tla2tools.jar")
    spec = (SPEC_DIR / "PinSlot.tla").read_text()
    config = (SPEC_DIR / "PinSlot.cfg").read_text().splitlines()
    for label, original, replacement, check in CONTROLS:
        if spec.count(original) != 1 or config.count(check) != 1:
            raise SystemExit(f"{label}: refresh its transition or configured check")
        kind, name = check.split()
        # TLC can omit the name of a violated temporal property. Check it in isolation.
        isolated_config = "\n".join(
            line for line in config if not line.startswith("PROPERTY ") or line == check
        )
        with tempfile.TemporaryDirectory(prefix="recortia-pin-slot-control-") as directory:
            root = Path(directory)
            model = root / "PinSlot.tla"
            cfg = root / "PinSlot.cfg"
            model.write_text(spec.replace(original, replacement))
            cfg.write_text(isolated_config + "\n")
            code, output = verifier["run_tlc"](java, jar, model, cfg, root / "states")
        if kind == "INVARIANT":
            expected_exit = 12
            expected = rf"Invariant {name} is violated"
        else:
            expected_exit = 13
            expected = rf"Temporal properties were violated|Action property {name} is violated"
        has_trace = "counter-example" in output or "behavior up to this point" in output
        if code != expected_exit or re.search(expected, output) is None or not has_trace:
            raise SystemExit(f"{label}: expected a counterexample for {name}, got exit {code}\n{output}")
        print(f"PASS {label}: {name} rejected the mutation (TLC exit {code})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
