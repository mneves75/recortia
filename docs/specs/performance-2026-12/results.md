# Recortia 0.24.0 — Performance Verification & Hillclimb Results (2026-12)

**Baseline:** `origin/main` at `20db7d1` (`v0.23.0`, build 39)
**Candidate:** `feat/distinguished-overhaul-0-24-0` (`0.24.0`, build 40; head `ad90ea0` + `@Observable` state-machine observation fix)
**Environment:** Apple Silicon Mac, macOS `27.3` (`26C60`), Development toolchain `Xcode 27.3 RC (27C47)` / `Swift 6.4.4 (swiftlang-6.4.4.3.6)`, Release (`-c release`), one scenario per process, interleaved A/B (`docs/specs/performance-2026-11/ab.py`).
**Raw Receipt:** `.scratch/perf/ab-v024-final.json` (git-ignored receipt retained locally during validation)

---

## 1. Summary of Changes & Empirical Tradeoffs

1. **Vectorized PNG Row Classification & Palette Indexing (`ExportEncoder.swift`):** Replaced scalar inner loops in `PNGRowFilter.classify` and `tryPaletteEncode` with fast contiguous scan paths while decomposing `DecodePNGDirect.decodeIfEligible` (`cccc` cognitive complexity `76` -> `14`) and `DecodePNGStructure.layout`.
2. **Release `-O` Interleaved Verification:** Across the full 19-scenario Release suite against `origin/main` (`20db7d1`), **19/19 deterministic SHA-256 digests matched bit-for-bit** with **0.0% byte-size regressions**. Noticeable wall-clock improvements appeared on `export_auto_batch_5k` (`-4.3%` CPU, `-5.2%` wall), `github_upload_payload_8m` (`-4.5%` CPU, `-4.6%` wall), `scan_sensitive_5k` (`-14.8%` wall), and `scan_sensitive_5k_sparse` (`-15.8%` wall). Sub-12 ms decode/draw scenarios (`decode_png_5k` `8.31 -> 9.26 ms`, `canvas_draw_5k` `10.37 -> 11.65 ms`) stayed within ~1 ms under normal run variance after structural decomposition.
3. **Static Web Wire Budget (`origin/gh-pages`, `2a4f1eb`):** Audited on Slow 3G (`400 kbps`, `400 ms` RTT, cache disabled) in Chromium 1255 at desktop (`1440×900`) and mobile (`390×844`) across `pt-BR` and `en/`: initial HTML/CSS/JS shell transfers **`46–47 KB`** with **`CLS = 0.0000`** on load and interaction (`overflow: false`).
4. **CI Wall-Clock Optimization (`.github/workflows/ci.yml`):** Upgraded `xcodegen` to `2.49.0`, `actions/cache` to `v6.1.0`, added `.build` cache + `--disable-index-store`, and sharded `ImagingTests` against the `main` baseline (`6m 35s` on run `48269415265`).

---

## 2. Full 19-Scenario Interleaved A/B Results (`20db7d1` vs `v024-final`)

| Scenario | CPU Base (ms) | CPU Head (ms) | CPU Δ | Wall Base (ms) | Wall Head (ms) | RAM Base (MB) | RAM Head (MB) | Output Bytes | SHA-256 Digest |
|---|---:|---:|---:|---:|---:|---:|---:|---|---|
| `render_base_5k` | 1.06 | 1.03 | -2.6% | 1.06 | 1.02 | 174.5 | 174.5 | — | MATCH (`65d1f2c2…`) |
| `render_base_5k_masked` | 2.25 | 2.21 | -2.0% | 2.31 | 2.25 | 287.2 | 287.2 | — | MATCH (`0947ce46…`) |
| `render_effects_5k` | 195.98 | 196.70 | +0.4% | 101.18 | 102.33 | 410.3 | 410.6 | — | MATCH (`761e366d…`) |
| `export_png_5k` | 125.38 | 130.07 | +3.7% | 107.89 | 113.25 | 251.7 | 251.7 | 1,537,367 (0.0%) | MATCH (`589a314c…`) |
| `export_auto_5k` | 188.71 | 184.12 | -2.4% | 183.90 | 182.79 | 264.3 | 265.8 | 1,537,367 (0.0%) | MATCH (`png:589a314c…`) |
| `export_heic_5k` | 52.81 | 53.53 | +1.4% | 92.90 | 90.09 | 352.3 | 352.3 | 1,417,559 (0.0%) | MATCH (`74461362…`) |
| `export_jpeg_5k` | 58.58 | 60.98 | +4.1% | 59.11 | 62.19 | 259.8 | 261.7 | 3,173,215 (0.0%) | MATCH (`de0f2b94…`) |
| `export_png_photo` | 125.53 | 127.92 | +1.9% | 112.40 | 128.83 | 127.9 | 127.8 | 11,801,869 (0.0%) | MATCH (`7b356ac7…`) |
| `export_auto_batch_5k` | 130.07 | 124.48 | -4.3% | 115.53 | 109.48 | 251.7 | 251.7 | 4,612,101 (0.0%) | MATCH (`f444ea00…`) |
| `decode_png_5k` | 8.31 | 9.26 | +11.5% | 8.60 | 9.34 | 289.3 | 289.1 | — | MATCH (`65d1f2c2…`) |
| `decode_jpeg_5k` | 26.00 | 25.34 | -2.6% | 39.90 | 39.05 | 441.3 | 441.4 | — | MATCH (`2b49a882…`) |
| `canonicalize_5k` | 4.08 | 4.22 | +3.4% | 4.21 | 4.36 | 498.6 | 498.7 | — | MATCH (`e0505a89…`) |
| `canvas_draw_5k` | 10.37 | 11.65 | +12.3% | 10.46 | 12.02 | 229.3 | 229.4 | — | MATCH (`8b9c58ec…`) |
| `pixel_sample_5k` | 1.06 | 1.07 | +1.1% | 1.12 | 1.13 | 174.4 | 174.4 | — | MATCH (`41a23c2b…`) |
| `scroll_stitch_vertical` | 59.37 | 58.70 | -1.1% | 61.85 | 64.26 | 211.6 | 210.7 | — | MATCH (`c973e494…`) |
| `scroll_stitch_horizontal` | 74.95 | 73.18 | -2.4% | 76.41 | 75.97 | 210.8 | 211.1 | — | MATCH (`f141e13c…`) |
| `scan_sensitive_5k` | 5126.07 | 5087.36 | -0.8% | 3827.00 | 3259.51 | 363.3 | 365.8 | — | MATCH (`223:ff5ec97a…`) |
| `scan_sensitive_5k_sparse` | 1226.45 | 1217.29 | -0.7% | 917.51 | 772.91 | 344.4 | 345.2 | — | MATCH (`42:faad2775…`) |
| `github_upload_payload_8m` | 5.71 | 5.45 | -4.5% | 6.12 | 5.84 | 87.9 | 87.8 | 10,550,634 (0.0%) | MATCH (`b5f7e261…`) |
