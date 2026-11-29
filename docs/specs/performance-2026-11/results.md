# Recortia 0.16.1 — Performance Hillclimb Results (2026-11)

**Baseline:** `main` at `ad980f514f734c557e00ecc0664885056bb988f3` (v0.16.0, build 31)
**Integrated 4-Track Head:** `82adac4` (`perf/swarm-hillclimb-2026-11`)
**Post-Adversarial-Fix Recheck Head:** `23fd42e` (`fix/adversarial-review-p1`, followed by UX/export follow-ups through `162ec5b` + bench literal fix `939e5e3`)
**Environment:** Apple Silicon Mac (Apple M5 Pro 18-core / 64 GB), macOS 27.3 (`26C5047e`), Xcode 27.2 (`27B52`), Swift 6.4.2 (`swiftlang-6.4.2.1.9`), Release (`-c release`), one scenario per process, interleaved A/B (`docs/specs/performance-2026-11/ab.py`).
**Raw Archived Data & Decision Ledger:**
- Integrated 19-scenario A/B JSON: `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/swarm-perf-2026-11/ab-integrated-4track-82adac4.json`
- 5-scenario post-adversarial recheck JSON: `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/swarm-perf-2026-11/ab-23fd42e-5touched.json`
- External hillclimb decision ledger (`decision.tsv`): `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/swarm-perf-2026-11/decision.tsv`

---

## 1. First-Principles Framing (Four Sharpening Answers)

1. **What a top macOS CoreGraphics/Swift performance engineer would do beyond micro-optimizing one loop:**
   - **Decouple interactive 120 Hz display from software export rendering (`EditorCanvasView`):** Eliminate per-frame ~7,500-rect nested checkerboard fills and full-5K (58 MB) CPU `.high` resamples on `MainActor` during pointer drags and loupe hovers by caching a display-resolution base backing (`EditorCanvasBackingCache`, strictly keyed by monotonic `renderSerial` and `privacyEpoch`), using a cached 16×16 pattern checkerboard (skipped under opaque bases), and memoizing pure `TextLayoutMetrics`/curved-arrow geometry on `MainActor`.
   - **Collapse 4–5× redundant 58 MB raster copies across Capture → Decode → Render → Export:** Request sRGB 32BGRA directly from `ScreenCaptureKit`, fast-path canonical and BGRA `ImageDecoder.canonicalize` via zero-copy/`vImage`, stop copying 58 MB in `RenderEngine.sanitizedLayerImages` when unmasked, combine 64-bit opacity/transparency normalization into one pass, encode opaque exports directly from RGB24 or lossless color-type-3 palette strips (`DirectPNGEncoder`) without ImageIO's `eXIf`/re-CRC round-trip, and reuse immutable `ShareSnapshot` across identical-option automatic export batch steps.
   - **Eliminate single-threaded byte-loop, allocation, and IPC taxes across Imaging, Scrolling, Launch, and Upload:** Vectorize PNG CRC/Adler-32 (`zlib`) and JPEG scan checks (`memchr`), sample canonical pixels in $O(1)$ without redrawing 5K canvases, vectorize scrolling luma/signatures/band detection and 32×32 cache-tiled transpose with single-allocation `assemble()`, batch `CopySymbolicHotKeys` lookups, and frame GitHub Base64 JSON payloads directly over one per-upload ephemeral `URLSession`.
   - **Prune zero-value Vision/Regex work with zero recall loss:** Cache `supportedRecognitionLanguages` once per process, fast-pack opaque canonical tiles without `.high` redraws, short-circuit mathematically constant tiles (zero contrast variance), and run exact linear byte pre-filters before `NSRegularExpression` matching.

2. **Rawest material measured:**
   - **CPU time (ms):** `getrusage(RUSAGE_SELF)` user+sys median and min/spread per iteration (load-resilient compute metric).
   - **Wall time (ms):** `ContinuousClock.now` median and min/spread per iteration (captures ANE/GPU Vision concurrency and scheduling overhead).
   - **Peak physical memory (MB):** `proc_pid_rusage(RUSAGE_INFO_V4)` `ri_lifetime_max_phys_footprint` and `peak_over_setup_mb`, isolated one scenario per process.
   - **Output & wire bytes:** Encoded PNG/JPEG/HEIC/Automatic file sizes and GitHub `PUT` HTTP body wire bytes.
   - **Deterministic correctness digests:** SHA-256 of decoded RGBA pixels, encoded outputs, stitched canvases, sampled colors, and exact sensitive-region counts + sorted bounding-box hashes.

3. **Exact methods, APIs, and measurement tools:**
   - Frozen Release SwiftPM harness (`docs/specs/performance-2026-11/bench/` — `bench` pure `-c release`, separate `bench-net` for `github_upload_payload_8m`) driven by interleaved `ab.py` (alternating `base` and `head` processes per scenario).
   - Verified macOS 26.0+ / Xcode 27.2 SDK APIs only: named narrow `zlib` imports (`crc32_z`, `adler32_z`, `deflateInit2_`, `deflate`, `deflateEnd`), `Accelerate/vImage` (`vImageConvert_RGBA8888toRGB888`, `vImagePermuteChannels_ARGB8888`), Swift SIMD (`SIMD4<Int32>`, `SIMD4<Float>`), `Darwin` (`memset_pattern4`, `memchr`), `NSColor(patternImage:)`, `CGContext.beginTransparencyLayer(in:auxiliaryInfo:)`, and `SCStreamConfiguration.colorSpaceName = CGColorSpace.sRGB`.

4. **External falsifiable proof:**
   - **19/19 deterministic SHA-256 digests match bit-for-bit** between `ad980f5` and `82adac4`, and **5/5 match** on the post-adversarial recheck (`23fd42e`).
   - Full `RED-01..05` privacy suite, `opaqueLossyExportsMatchComposited` byte equality, `ScrollDigestTests`/`ScrollHorizontalTests` byte-identical vertical & horizontal stitches, `SensitiveTextTests` + `SensitiveTextRecallTests` 100% exact region/box parity, `ArchitectureBoundaryScanTests` (5/5), and two-model adversarial review (`gpt-6.2-astra` + independent reviewer) confirming 0 introduced P0/P1 regressions on `162ec5b`.

### 5-Year Architectural Hindsight

- **Kept pure `Domain` and single `ShareSnapshot` gate:** Zero AppKit/CoreGraphics leakage into `Domain`, zero bypass of `ExportPipeline` → `ShareSnapshot`, and zero private APIs.
- **No speculative Metal rewrite:** Display-scaled `CGImage` backing + 16×16 pattern checkerboard already dropped 5K interactive canvas redraws from `43.11 ms` to `2.02 ms` CPU (`21.4×`), staying well inside 120 Hz ProMotion budgets without taking on Metal shader/context lifecycle complexity.
- **Keying caches by monotonic serial, not pointer identity:** Adversarial testing proved `ObjectIdentifier(CGImage)` suffered a 99% ABA collision rate (198/200 recycled addresses); monotonic `EditorModel.renderSerial` eliminates address-reuse aliasing permanently.
- **Bounded working memory and strict Swift pointer semantics:** Encoding PNG in 64-row strips (~2.5 MB scratch), charging `RenderEffects.blur`'s scratch plane + `colSums` explicitly in `RenderEngine.checkBudget`, and using `loadUnaligned`/`storeBytes` instead of typed `assumingMemoryBound(to: UInt32.self)` ensure safety scales cleanly with future Swift strict-aliasing optimizations and larger displays.

---

## 2. Full 19-Scenario Interleaved A/B Results (`ad980f5` vs `82adac4`)

Source: `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/swarm-perf-2026-11/ab-integrated-4track-82adac4.json` (Release `-c release`, interleaved per scenario, one scenario per process).

| Scenario | CPU Base (ms) | CPU Head (ms) | CPU Δ | Wall Base (ms) | Wall Head (ms) | Peak RAM Base (MB) | Peak RAM Head (MB) | RAM Δ (MB) | Bytes Base → Head (Δ) | SHA-256 Digest |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| `render_base_5k` | 13.07 | 1.77 | **−86.5%** (7.39×) | 85.95 | 9.22 | 329.4 | 174.6 | **−154.8** | — | MATCH (`65d1f2c2…`) |
| `render_base_5k_masked` | 13.32 | 3.91 | **−70.7%** (3.41×) | 148.68 | 29.82 | 329.5 | 287.3 | **−42.2** | — | MATCH (`0947ce46…`) |
| `render_effects_5k` | 717.56 | 396.99 | **−44.7%** (1.81×) | 6705.20 | 3225.02 | 490.1 | 399.8 | **−90.3** | — | MATCH (`4b4a8359…`) |
| `export_png_5k` | 200.79 | 183.37 | **−8.7%** (1.10×) | 1999.56 | 1789.36 | 311.9 | 374.0 | +62.1 | 1,962,159 → 1,537,367 (**−21.6%**) | MATCH (`589a314c…`) |
| `export_auto_5k` | 287.27 | 225.45 | **−21.5%** (1.27×) | 2276.19 | 1681.02 | 331.8 | 382.9 | +51.2 | 1,962,159 → 1,537,367 (**−21.6%**) | MATCH (`png:589a…`) |
| `export_heic_5k` | 94.92 | 102.15 | +7.6% *(noise)* | 496.09 | 419.13 | 368.4 | 352.9 | **−15.5** | 1,417,559 → 1,417,559 (0.0%) | MATCH (`74461362…`) |
| `export_jpeg_5k` | 115.85 | 102.19 | **−11.8%** (1.13×) | 892.28 | 743.93 | 276.3 | 263.3 | **−13.0** | 3,173,215 → 3,173,215 (0.0%) | MATCH (`de0f2b94…`) |
| `export_png_photo` | 439.48 | 161.36 | **−63.3%** (2.72×) | 3349.71 | 1109.59 | 195.7 | 194.6 | **−1.1** | 14,716,675 → 11,801,869 (**−19.8%**) | MATCH (`7b356ac7…`) |
| `export_auto_batch_5k` | 636.40 | 178.88 | **−71.9%** (3.56×) | 5385.55 | 1719.62 | 330.7 | 377.4 | +46.7 | 5,886,477 → 4,612,101 (**−21.6%**) | MATCH (`f444ea00…`) |
| `decode_png_5k` | 347.41 | 125.92 | **−63.8%** (2.76×) | 2361.22 | 943.97 | 380.2 | 432.3 | +52.1 | in: 1,932,119 → 912,270 (**−52.8%**) | MATCH (`65d1f2c2…`) |
| `decode_jpeg_5k` | 62.48 | 47.02 | **−24.7%** (1.33×) | 374.98 | 219.64 | 457.7 | 443.5 | **−14.2** | in: 3,188,050 → 3,188,050 (0.0%) | MATCH (`2b49a882…`) |
| `canonicalize_5k` | 75.06 | 13.67 | **−81.8%** (5.49×) | 688.85 | 166.31 | 442.3 | 498.8 | +56.5 | — | MATCH (`e0505a89…`) |
| `canvas_draw_5k` *(stateless)* | 14.84 | 14.97 | +0.9% *(flat)* | 119.64 | 125.73 | 249.9 | 229.2 | **−20.8** | — | MATCH (`8b9c58ec…`) |
| `pixel_sample_5k` | 5.21 | 2.32 | **−55.5%** (2.25×) | 23.63 | 36.93 *(min 3.17)* | 174.4 | 174.5 | +0.1 | — | MATCH (`41a23c2b…`) |
| `scroll_stitch_vertical` | 302.72 | 105.69 | **−65.1%** (2.86×) | 3400.96 | 1085.28 | 253.2 | 211.1 | **−42.1** | 14 → 14 frames | MATCH (`c973e494…`) |
| `scroll_stitch_horizontal` | 368.00 | 136.94 | **−62.8%** (2.69×) | 2034.93 | 651.99 | 236.3 | 211.4 | **−24.9** | 14 → 14 frames | MATCH (`f141e13c…`) |
| `scan_sensitive_5k` *(dense)* | 5218.75 | 5119.02 | −1.9% *(within spread)* | 7464.50 | 7164.61 | 346.1 | 346.6 | +0.5 | 223 → 223 regions | MATCH (`223:ff5e…`) |
| `scan_sensitive_5k_sparse` | 1996.37 | 1351.20 | **−32.3%** (1.48×) | 2990.07 | 2834.69 | 310.2 | 326.8 | +16.6 | 42 → 42 regions | MATCH (`42:faad…`) |
| `github_upload_payload_8m` | 12.69 | 8.50 | **−33.0%** (1.49×) | 45.41 | 10.91 | 109.1 | 98.0 | **−11.1** | wire: 10,607,271 → 10,550,634 (**−0.53%**) | MATCH (`b5f7e261…`) |

**Methodological notes on specific rows:**
- **`canvas_draw_5k` vs live `EditorCanvasView`:** `canvas_draw_5k` exercises the stateless `EditorCanvasRenderer.draw` export-parity path (which intentionally holds no backing cache) and remains flat in CPU (`+0.9%`) while dropping peak RAM by `−20.8 MB`. Interactive `EditorCanvasView` redraws (H8) and drag ticks (H9) were measured in Track C's standalone Release harness: 5K opaque redraws dropped **43.11 ms → 2.02 ms CPU/frame (21.4× faster)**, checkerboard fills dropped **1.43 ms → 0.564 ms (2.5×, 0 ms under opaque base)**, and 100 drag ticks across 10 text annotations dropped **28.25 ms → 1.058 ms CPU (26.7× faster)**.
- **`export_heic_5k`:** CPU delta (`+7.6%`, `7.2 ms`) is strictly inside the measured CPU spread (`15.87 ms` base / `18.12 ms` head), while median wall time fell `−15.5%` (`496.09 → 419.13 ms`) and peak RAM fell `−15.5 MB`.
- **`decode_png_5k` input bytes:** Benchmark setup encodes the 5K UI fixture via `ExportPipeline`; on `head`, `DirectPNGEncoder` automatically selects lossless color-type-3 palette PNG (`912,270 B` vs `1,932,119 B`, **−52.8% smaller**), matching the real-world Recortia save→reopen pipeline.
- **Peak RAM shifts (`export_png_5k`, `export_auto_5k`, `export_auto_batch_5k`, `decode_png_5k`, `canonicalize_5k`):** Every scenario stays below SPEC §10's 512 MiB ceiling (max measured peak across all 19 scenarios on `head`: `498.8 MB` in `canonicalize_5k`, `443.5 MB` in `decode_jpeg_5k`, `399.8 MB` in `render_effects_5k`).

---

## 3. Post-Adversarial-Fix Recheck (`ad980f5` vs `23fd42e`, 5 Touched Scenarios)

After closing all 5 P1 blockers and 8 actionable P2 findings from the cross-model adversarial review (`#53` → `#59`), every benchmarked path touched by the fixes was re-measured via interleaved A/B (`ab-23fd42e-5touched.json`):

| Scenario | Adversarial Fix Verified | CPU Base (ms) | CPU Head `23fd42e` (ms) | CPU Δ | Peak RAM Base → Head (MB) | Digest |
|---|---|---:|---:|---:|---|---|
| `canvas_draw_5k` | Monotonic `renderSerial` cache key (P1 #3) + `withExtendedLifetime` (P2 #1) | 14.49 | 14.57 | +0.5% *(flat)* | 249.9 → 229.1 (−20.8) | MATCH |
| `export_png_5k` | Scoped `z_stream` pointer + IDAT cap (P2 #2) | 211.42 | 193.08 | **−8.7%** | 311.9 → 373.4 (+61.5) | MATCH |
| `render_effects_5k` | Blur scratch + `colSums` budget accounting (P1 #4) | 721.45 | 408.35 | **−43.4%** | 450.6 → 400.3 (−50.3) | MATCH |
| `scan_sensitive_5k_sparse` | Exact constant-tile (`== 0`) threshold (P2 #7) | 2188.72 | 1459.59 | **−33.3%** | 316.5 → 317.5 (+1.0) | MATCH |
| `scroll_stitch_horizontal` | Raw unaligned `transposeRaw` removing UB (P1 #5) | 394.40 | 156.89 | **−60.2%** | 248.5 → 209.2 (−39.4) | MATCH |

Zero performance regressions were introduced by the safety and correctness hardening.

---

## 4. Hypothesis Ledger (H1–H15 + Rejected Sub-Attempts)

Full machine-readable ledger: `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/swarm-perf-2026-11/decision.tsv`.

| ID | Track | Commit(s) | Mechanism | Decision | Verified Impact |
|---|---|---|---|---|---|
| **H1** | A | `e34205b` | Named `zlib` `crc32_z`/`adler32_z` for PNG validation + `Darwin.memchr` for JPEG `0xFF` marker/single-scan checks | **KEPT** | `decode_png_5k` −70.2% CPU (358→107 ms); `decode_jpeg_5k` −10.1% CPU; `export_png_photo` −14.4% CPU |
| **H2** | A | `5dda6ce` | Zero-copy opaque `noneSkipLast` view (`AlphaScan` 64-bit), `PNGRowFilter` (`NONE`/`UP`), skip opaque lossy `flatten` | **KEPT** | `export_png_5k` −16.5% bytes & −7.7% CPU; `export_auto_5k` −18.6% CPU; `export_png_photo` −15.9% bytes |
| **H3** | A | `2422cef`, `3c1999e` | Zero-copy canonical sRGB RGBA8 + `vImage` BGRA/BGRX/RGBX fast-paths (guarded by `image.decode == nil`) + disable ImageIO double cache | **KEPT** | `canonicalize_5k` −81.8% CPU (75.1→13.7 ms); `decode_jpeg_5k` −24.7% CPU; `decode_png_5k` −63.8% cumulative CPU |
| **H4** | A | `e171ed1`, `fd84d0f` | Streaming 64-row `DirectPNGEncoder` (RGB24 + lossless color-type-3 palette when unique opaque colors ≤256) with scoped `z_stream` & IDAT cap | **KEPT** | `export_png_photo` −63.3% CPU & −19.8% bytes; `export_png_5k` −21.6% bytes; 5K UI palette PNG −52.8% bytes (1.93 MB→912 KB) |
| **H5** | B | `3c2ea68`, `d36be96`, `70b2edc` | Zero-copy unmasked `sanitizedLayerImages`, cached sRGB `CGColorSpace`, `memset_pattern4` fills, 64-bit `isOpaque`/normalize/bounds | **KEPT** | `render_base_5k` −86.5% CPU (7.39×) & −154.8 MB RAM; `render_base_5k_masked` −70.7% CPU & −42.2 MB RAM |
| **H6** | B | `e846cbd`, `b0c17e9` | `SIMD4<Int32>` `RenderEffects` blur/pixelate + bounded `beginTransparencyLayer(in:)` + explicit blur scratch budget accounting | **KEPT** | `render_effects_5k` −44.7% CPU (−43.4% post-fix) & −90.3 MB RAM (peak 490→400 MB) |
| **H7** | B | `c7d7144` | Direct canonical byte-offset sampling in `PixelSampler` without 5K `CGContext` redraw | **KEPT** | `pixel_sample_5k` −55.5% CPU (5.21→2.32 ms; standalone 5.05→1.59 ms) |
| **H8** | C | `7732400`, `df5eabd` | `EditorCanvasBackingCache` (display-scaled base keyed by monotonic `renderSerial` + `privacyEpoch`), 16×16 `NSColor(patternImage:)` checkerboard, guarded `invalidateCursorRects` | **KEPT** | Standalone 5K opaque canvas redraw 43.11→2.02 ms CPU (**21.4×**); checkerboard 1.43→0.564 ms (0 ms opaque); `canvas_draw_5k` RAM −20.8 MB |
| **H8-sub** | C | *(reverted)* | Vector `CGPattern` callback checkerboard tile | **REJECTED** | Measured **4.28 ms/frame** vs 1.43 ms baseline and 0.564 ms `NSColor(patternImage:)` — rejected empirically |
| **H9** | C | `1e236a2` | MainActor memoization of pure `TextLayoutMetrics`/curved-arrow validity + narrowed SwiftUI `@Observable` reads | **KEPT** | Standalone 100 drag ticks / 10 text items: 28.25→1.058 ms CPU (**26.7×**); 0 extra Core Text layouts during drag |
| **H10** | D | `1492a0b`, `9a5ece7` | Zero-copy `ScrollFrame`, `SIMD4<Float>` luma/signatures/bands/zero-alloc `changedCount`, 32×32 tiled raw-unaligned transpose, single-alloc `assemble()`, sRGB `SCStream` | **KEPT** | `scroll_stitch_vertical` −65.1% CPU & −42.1 MB RAM; `scroll_stitch_horizontal` −62.8% CPU (−60.2% post-fix) & −24.9 to −39.4 MB RAM; bit-identical digests |
| **H11** | E | `a908f70`, `18e4f8e` | Process-cached Vision languages, tightly packed `noneSkipLast` tile fast-path, exact constant-tile (`== 0`) skip, linear byte regex pre-filter | **KEPT** | `scan_sensitive_5k_sparse` −32.3% CPU (−33.3% post-fix); exact 223/223 & 42/42 region parity |
| **H11-sub** | E | *(rejected)* | Raising `SensitiveTextScanner` `concurrentTiles` from `3` to `6` | **REJECTED** | Increased dense CPU (`5405.6 → 5605.9 ms`) and spiked peak RAM (`331.9 → 401.1 MB`, +69 MB) — kept `3` |
| **H12** | F | `a80d736` | Single `SCShareableContent` IPC per capture + GPU sRGB `32BGRA` `SCStreamConfiguration` | **KEPT** | Eliminates duplicate WindowServer IPC and CPU P3→sRGB color matching on live captures |
| **H13** | F | `de32623`, `0256dd4` | Reuse immutable `ShareSnapshot` across identical-option automatic export batch steps (retaining every live consent/folder/preference recheck) | **KEPT** | `export_auto_batch_5k` **−71.9% CPU** (636.4→178.9 ms, 3.56×), **−68.1% wall** (5385→1720 ms), −21.6% bytes |
| **H14** | F | `da01f39` | Single `CopySymbolicHotKeys` batch per refresh, one-time legacy keychain delete marker, single-pass `SettingsStore` JSON decode, lazy HEIC capability probe | **KEPT** | Eliminates up to 9× redundant IPC per shortcut refresh and redundant startup work |
| **H15** | F | `e951e5a` | Direct `Data` Base64 JSON payload framing (zero `String`/`JSONEncoder` `\/` escaping) + per-upload ephemeral `URLSession` reuse | **KEPT** | `github_upload_payload_8m` **−33.0% CPU**, **−76.0% wall**, **−11.1 MB RAM**, −56,637 B wire bloat |
