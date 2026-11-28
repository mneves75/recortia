# Frozen driver (swarm hillclimb 2026-11): builds the bench in release, runs each scenario in P
# separate processes and reports the median of per-process medians plus deterministic digests.
# Usage: python3 -I run.py <label> [scenario ...]
# RECORTIA_BENCH_PACKAGE selects another copy of the harness; results go to
# <repo>/.scratch/perf/results-<label>.json.
import json
import os
import statistics
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH = os.environ.get("RECORTIA_BENCH_PACKAGE", os.path.join(HERE, "bench"))
OUT = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".scratch", "perf"))
ENV = dict(os.environ, DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer")

# scenario: (processes, iterations, target)
SCEN = {
    "render_base_5k": (3, 5, "bench"),
    "render_base_5k_masked": (3, 5, "bench"),
    "render_effects_5k": (3, 3, "bench"),
    "export_png_5k": (3, 5, "bench"),
    "export_auto_5k": (3, 5, "bench"),
    "export_heic_5k": (3, 3, "bench"),
    "export_jpeg_5k": (3, 5, "bench"),
    "export_png_photo": (3, 5, "bench"),
    "export_auto_batch_5k": (3, 3, "bench"),
    "decode_png_5k": (3, 5, "bench"),
    "decode_jpeg_5k": (3, 5, "bench"),
    "canonicalize_5k": (3, 5, "bench"),
    "canvas_draw_5k": (3, 5, "bench"),
    "pixel_sample_5k": (3, 5, "bench"),
    "scroll_stitch_vertical": (3, 3, "bench"),
    "scroll_stitch_horizontal": (3, 3, "bench"),
    "scan_sensitive_5k": (2, 2, "bench"),
    "scan_sensitive_5k_sparse": (2, 2, "bench"),
    "github_upload_payload_8m": (3, 5, "bench-net"),
}

if len(sys.argv) < 2:
    sys.exit("usage: python3 -I run.py <label> [scenario ...]")
label = sys.argv[1]
chosen = sys.argv[2:] or list(SCEN)
for s in chosen:
    if s not in SCEN:
        sys.exit(f"unknown scenario: {s}")


def build_target(package, target):
    cmd = ["xcrun", "swift", "build", "-c", "release", "--package-path", package, "--product", target]
    if target == "bench-net":
        cmd += ["--scratch-path", os.path.join(package, ".build-net"), "-Xswiftc", "-enable-testing"]
    b = subprocess.run(cmd, env=ENV, capture_output=True, text=True)
    if b.returncode:
        sys.exit(f"build {target} failed:\n" + b.stdout[-3000:] + b.stderr[-3000:])
    base_dir = os.path.join(package, ".build-net" if target == "bench-net" else ".build")
    for rel in (f"release/{target}", f"out/Products/Release/{target}"):
        candidate = os.path.join(base_dir, rel)
        if os.path.exists(candidate):
            return candidate
    sys.exit(f"no {target} executable under {base_dir}")


needed_targets = {SCEN[s][2] for s in chosen}
exes = {t: build_target(BENCH, t) for t in sorted(needed_targets)}

summary = {}
for s in chosen:
    procs, iters, target = SCEN[s]
    runs = []
    for _ in range(procs):
        r = subprocess.run([exes[target], s, str(iters)], capture_output=True, text=True, timeout=900)
        if r.returncode:
            sys.exit(f"{s} failed: {r.stderr[-2000:]}")
        runs.append(json.loads(r.stdout.strip().splitlines()[-1]))
    agg = {k: statistics.median(x[k] for x in runs) for k in runs[0] if isinstance(runs[0][k], (int, float))}
    agg["cpu_ms_spread"] = max(x["cpu_ms_median"] for x in runs) - min(x["cpu_ms_median"] for x in runs)
    agg["wall_ms_spread"] = max(x["wall_ms_median"] for x in runs) - min(x["wall_ms_median"] for x in runs)
    for k in ("digest", "format"):
        if k in runs[0]:
            vals = {x[k] for x in runs}
            if len(vals) != 1:
                sys.exit(f"{s} non-deterministic {k}: {vals}")
            agg[k] = runs[0][k]
    summary[s] = agg
    disp = {k: (round(v, 2) if isinstance(v, float) else v) for k, v in agg.items()}
    if "digest" in disp:
        disp["digest"] = disp["digest"][:16]
    print(s, json.dumps(disp), flush=True)

os.makedirs(OUT, exist_ok=True)
out = os.path.join(OUT, f"results-{label}.json")
with open(out, "w") as f:
    json.dump(summary, f, indent=1, sort_keys=True)
print("saved", out)
