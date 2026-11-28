# Interleaved A/B driver (swarm hillclimb 2026-11): builds two copies of the frozen harness (each
# bound to its own RecortiaKit tree), alternates base and head processes within every scenario so
# host load changes hit both sides alike, and verifies deterministic digests on bit-exact scenarios.
# Usage: python3 -I ab.py <base-package> <head-package> <label> [scenario ...]
# Output: <repo>/.scratch/perf/ab-<label>.json
import json
import os
import statistics
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".scratch", "perf"))
ENV = dict(os.environ, DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer")

# scenario: (processes per side, iterations, target, bit_exact_digest)
SCEN = {
    "render_base_5k": (3, 5, "bench", True),
    "render_base_5k_masked": (3, 5, "bench", True),
    "render_effects_5k": (3, 3, "bench", True),
    "export_png_5k": (3, 5, "bench", True),
    "export_auto_5k": (3, 5, "bench", False),
    "export_heic_5k": (3, 3, "bench", False),
    "export_jpeg_5k": (3, 5, "bench", False),
    "export_png_photo": (3, 5, "bench", True),
    "export_auto_batch_5k": (3, 3, "bench", True),
    "decode_png_5k": (3, 5, "bench", True),
    "decode_jpeg_5k": (3, 5, "bench", True),
    "canonicalize_5k": (3, 5, "bench", True),
    "canvas_draw_5k": (3, 5, "bench", True),
    "pixel_sample_5k": (3, 5, "bench", True),
    "scroll_stitch_vertical": (3, 3, "bench", True),
    "scroll_stitch_horizontal": (3, 3, "bench", True),
    "scan_sensitive_5k": (2, 2, "bench", True),
    "scan_sensitive_5k_sparse": (2, 2, "bench", True),
    "github_upload_payload_8m": (3, 5, "bench-net", True),
}

if len(sys.argv) < 4:
    sys.exit("usage: python3 -I ab.py <base-package> <head-package> <label> [scenario ...]")
base_pkg, head_pkg, label = sys.argv[1:4]
chosen = sys.argv[4:] or list(SCEN)
for s in chosen:
    if s not in SCEN:
        sys.exit(f"unknown scenario: {s}")


def build_target(package, target):
    cmd = ["xcrun", "swift", "build", "-c", "release", "--package-path", package, "--product", target]
    if target == "bench-net":
        cmd += ["--scratch-path", os.path.join(package, ".build-net"), "-Xswiftc", "-enable-testing"]
    b = subprocess.run(cmd, env=ENV, capture_output=True, text=True)
    if b.returncode:
        sys.exit(f"build {package} ({target}) failed:\n" + b.stdout[-3000:] + b.stderr[-3000:])
    base_dir = os.path.join(package, ".build-net" if target == "bench-net" else ".build")
    for rel in (f"release/{target}", f"out/Products/Release/{target}"):
        candidate = os.path.join(base_dir, rel)
        if os.path.exists(candidate):
            return candidate
    sys.exit(f"no {target} executable under {base_dir}")


needed_targets = sorted({SCEN[s][2] for s in chosen})
exe = {
    "base": {t: build_target(base_pkg, t) for t in needed_targets},
    "head": {t: build_target(head_pkg, t) for t in needed_targets},
}

summary = {}
mismatches = []
for s in chosen:
    procs, iters, target, bit_exact = SCEN[s]
    runs = {"base": [], "head": []}
    for _ in range(procs):
        for side in ("base", "head"):
            r = subprocess.run([exe[side][target], s, str(iters)], capture_output=True, text=True, timeout=900)
            if r.returncode:
                sys.exit(f"{side} {s} failed: {r.stderr[-2000:]}")
            runs[side].append(json.loads(r.stdout.strip().splitlines()[-1]))
    summary[s] = {}
    for side, xs in runs.items():
        agg = {k: statistics.median(x[k] for x in xs) for k in xs[0] if isinstance(xs[0][k], (int, float))}
        agg["cpu_ms_spread"] = max(x["cpu_ms_median"] for x in xs) - min(x["cpu_ms_median"] for x in xs)
        agg["wall_ms_spread"] = max(x["wall_ms_median"] for x in xs) - min(x["wall_ms_median"] for x in xs)
        for k in ("digest", "format"):
            if k in xs[0]:
                agg[k] = xs[0][k]
        summary[s][side] = agg

    b, h = summary[s]["base"], summary[s]["head"]
    digest_ok = True
    if "digest" in b and "digest" in h and b["digest"] != h["digest"]:
        digest_ok = False
        if bit_exact:
            mismatches.append((s, b["digest"], h["digest"]))
    line = {
        "cpu_base": round(b["cpu_ms_median"], 2),
        "cpu_head": round(h["cpu_ms_median"], 2),
        "cpu_delta_pct": round(100 * (h["cpu_ms_median"] / b["cpu_ms_median"] - 1), 1),
        "wall_base": round(b["wall_ms_median"], 2),
        "wall_head": round(h["wall_ms_median"], 2),
        "wall_delta_pct": round(100 * (h["wall_ms_median"] / b["wall_ms_median"] - 1), 1),
        "spread_base": round(b["cpu_ms_spread"], 2),
        "spread_head": round(h["cpu_ms_spread"], 2),
        "peak_base": round(b["peak_footprint_mb"], 1),
        "peak_head": round(h["peak_footprint_mb"], 1),
    }
    if "bytes" in b:
        line.update(
            bytes_base=int(b["bytes"]),
            bytes_head=int(h["bytes"]),
            bytes_delta_pct=round(100 * (h["bytes"] / b["bytes"] - 1), 1),
        )
    if "digest" in b:
        line["digest"] = "MATCH" if digest_ok else ("MISMATCH_FAIL" if bit_exact else "CHANGED_INFO")
    print(s, json.dumps(line), flush=True)

os.makedirs(OUT, exist_ok=True)
out = os.path.join(OUT, f"ab-{label}.json")
with open(out, "w") as f:
    json.dump(summary, f, indent=1, sort_keys=True)
print("saved", out)

if mismatches:
    for s, bd, hd in mismatches:
        print(f"DIGEST_MISMATCH {s}: base={bd} head={hd}", file=sys.stderr)
    sys.exit(3)
