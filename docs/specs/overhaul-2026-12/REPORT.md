# Recortia 2026-12 Overhaul Report (`0.18.0`, build 34)

**Baseline:** `main` at `4ab16a5` (`0.17.0`, build 33 — PR #55 squash-merged)
**Branch / PR:** `feat/overhaul-2026-12-integration` (PR #61)
**Toolchain:** macOS 27.3 (`26C5056a`), Xcode 27.2 (`27B52`), Swift 6.4.2 (`swiftlang-6.4.2.1.9`), deployment target macOS 26.0 (ADR-008)

---

## 1. Track A — Performance Hillclimb (Post-Security Final Release A/B)

Measured via frozen Release (`-c release`) SwiftPM harness (`docs/specs/performance-2026-11/ab.py`, interleaved base vs. head, one scenario per process) on `4ab16a5` vs. post-Phase-3 `a7b899f`. Every single scenario verified **bit-exact SHA-256 MATCH** (`9/9`).

| Scenario | Metric | Baseline (`4ab16a5`) | Overhaul (`0.18.0`) | Delta | Peak RAM (Base → Head) | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| `decode_png_5k` | CPU / wall | 68.84 ms / 68.88 ms | **6.91 ms / 6.90 ms** | **−90.0% (9.96×)** | 431.4 → **317.5 MB (−113.9 MB)** | MATCH |
| `render_effects_5k` | CPU / wall | 249.25 ms / 161.05 ms | **193.23 ms / 100.67 ms** | **−22.5% CPU / −37.5% wall** | 468.4 → **466.5 MB (−1.9 MB)** | MATCH |
| `scroll_stitch_horizontal` | CPU / wall | 75.45 ms / 76.00 ms | **52.64 ms / 52.63 ms** | **−30.2% CPU / −30.8% wall** | 208.8 → 209.1 MB (+0.3 MB) | MATCH |
| `scroll_stitch_vertical` | CPU / wall | 58.18 ms / 58.20 ms | **46.22 ms / 48.28 ms** | **−20.6% CPU / −17.0% wall** | 209.3 → 209.9 MB (+0.6 MB) | MATCH |
| `export_auto_batch_5k` | CPU / wall | 135.03 ms / 133.09 ms | **124.82 ms / 119.61 ms** | **−7.6% CPU / −10.1% wall** | 454.6 → **321.7 MB (−132.9 MB)** | MATCH |
| `export_png_5k` | CPU / wall | 135.79 ms / 134.08 ms | **133.70 ms / 132.07 ms** | **−1.5% CPU** (bytes 1,537,367) | 371.2 → **311.1 MB (−60.1 MB)** | MATCH |
| `export_png_photo` | RAM / bytes | 234.9 MB / 11,801,869 B | **197.3 MB / 11,801,869 B** | **−37.6 MB RAM** (bytes matched*) | 234.9 → **197.3 MB (−37.6 MB)** | MATCH |
| `decode_jpeg_5k` | CPU / wall | 33.60 ms / 47.14 ms | **30.42 ms / 43.74 ms** | **−9.5% CPU / −7.2% wall** | 441.4 → 441.1 MB (−0.3 MB) | MATCH |
| `canonicalize_5k` | CPU / wall | 3.80 ms / 3.97 ms | **3.77 ms / 3.79 ms** | −0.7% CPU (zero-init retained*) | 498.5 → 498.6 MB (+0.1 MB) | MATCH |

\* **Tradeoffs:**
- **Security vs. Speed (`H-A3c`, `ScrollFrame`):** Uninitialized `RenderRaster` allocation initially cut `canonicalize_5k` CPU by −48% and RAM by −84 MB, but Phase 3 security auditing identified that `CGContext.draw` has no failure status on lazy-decoded corrupt images; `DecodeImage.canonical`, `RenderRaster(image:)`, and `ScrollFrame.rgba` fallbacks all use zero-initialized allocation so uninitialized heap bytes can never leak into a rendered image. Only deterministic full-frame overwrites (opaque `.solid` fill) retain `RenderRaster(uninitializedWidth:height:)`.
- **Cross-macOS `AutomaticFormatRule` stability (`H-A2d`):** Keeping direct-to-PNG streaming (`streamZlibPNG`) and direct vImage stride on interface captures while retaining the `Up` filter on photographic captures preserves the −38 MB to −133 MB peak RAM reductions without shifting photographic PNG byte counts across `AutomaticFormatRule`'s 2 MB threshold between macOS 26 and macOS 27 ImageIO JPEG encoders.

### Hillclimb Decision Ledger (9 Hypotheses: 5 Kept, 4 Reverted)

| ID | Change | Outcome | Verdict |
| --- | --- | --- | --- |
| `H-A1` | `DecodePNGDirect`: single-pass validated zlib inflate + unfilter for standard 8-bit sRGB PNGs (types 2, 3, 6) | −90.0% CPU, −113.9 MB RAM, SHA-256 MATCH | **KEEP** |
| `H-A2a` | Multi-filter per-row min-SAD search | +208.7% CPU on 5K, +334.5% CPU on photo | **REVERT** |
| `H-A2b` | `COMPRESSION_ZLIB` replacing zlib level 3 | −8.8% bytes, +50.2%..+57.2% CPU | **REVERT** |
| `H-A2e` | Sub filter + `Z_RLE` on interface RGB24 | +1.4% CPU, +184.1% bytes | **REVERT** |
| `H-A2d` | Direct-to-PNG streaming (`streamZlibPNG`) + direct vImage stride on interface + `SIMD16` `Up` filter | −60..−133 MB RAM, −7.6% batch CPU, SHA-256 MATCH (Average reverted for macOS 26 `AutomaticFormatRule` stability) | **KEEP (hardened)** |
| `H-A3a` | Rounded-card shadow interior exclusion + bounded 4-corner background snapshot + direct integer offset copy + earlier buffer release | −22.5% CPU, −37.5% wall on `render_effects_5k`, SHA-256 MATCH | **KEEP** |
| `H-A3b` | Fused `ScrollFrame` luma+signature + 4×4 NEON transpose + 4-way SIMD4 coarse search | −30.2% horizontal CPU, −20.6% vertical CPU, SHA-256 MATCH | **KEEP** |
| `H-A3b-r2` | `SIMD8` unroll + 5-closure `changedCount4` | +8.4% regression vs base (register spilling) | **REVERT** |
| `H-A3c` | Fused SIMD4 BGRX→RGBA canonicalization (`DecodeImage.permuteToCanonicalRGBA`) | −9.5% `decode_jpeg_5k` CPU (fallback zero-init preserved for safety) | **KEEP (hardened)** |

---

## 2. Track B — Pure-Domain State Machines & TLA+ Verification

Four lifecycle-critical state machines extracted into pure `Domain` (zero AppKit/Foundation I/O) with corresponding TLA+ specifications in `specs/tla/` and fail-closed verification runner `scripts/verify-tla.py`:

| Model | Domain Type | Invariants Verified | TLC States (Generated / Distinct / Depth) |
| --- | --- | --- | --- |
| `CaptureMaskExport` | `CaptureMaskExportStateMachine` | Model evidence: fail-closed masking, frozen batch baseline, abstract receipt routing (production receipt queuing on masking dismissal is verified separately by `EditorModel` tests) | 4,820 / 1,418 / 13 |
| `ImportSlot` | `ImportSlotStateMachine` | Single-slot admission, cancellation release, zero leaked assets | 5,245 / 920 / 13 |
| `ScrollSession` | `ScrollSessionStateMachine` | `pauseEpoch` fencing, `autoStep` preference gating, Accept/Discard exclusion | 41,003 / 7,760 / 28 |
| `SettingsPrivacy` | `SettingsPrivacyStateMachine` | Fail-closed masking on unverified/corrupt/future sealed blobs, `UnsupportedSchemaPreservesBlob` | 19,560 / 1,491 / 12 |
| **Total** | **4 TLA+ specs + `PinSlotStateMachine`** | **All invariants & safety properties** | **70,628 generated / 11,589 distinct, 0 errors** |

---

## 3. Track C — Historical Bug-to-Property-Test Suite

22 deterministic seeded (`SplitMix64`) property/fuzz tests covering `SEC-01`–`SEC-42`, `RED-01`–`RED-04`, and `G-01`–`G-11` across all 4 `RecortiaKit` test targets (`DomainTests`, `ImagingTests`, `FeaturesTests`, `MacPlatformTests`). Full matrix: [property-tests-matrix.md](property-tests-matrix.md).

---

## 4. Track D — Codebase Simplification & Zero Warnings

- **−222 net LOC** across 41 touched files in Track D (`402 insertions, 624 deletions`), consolidating `FilePanelPresenter.exportSavePanel`, `Rect.cg`/`RGBA.nsColor`, `EditorInspectorView`, `SettingsWindowController`, and E2E helpers.
- Eliminated all remaining Swift 6 / `#StrictMemorySafety` compiler warnings across `RecortiaKit` and `Recortia`.
- Preserved `100%` localization parity across all extracted strings (`en` / `pt-BR`).

---

## 5. Track F — CI Pipeline Acceleration

- Parallelized `scripts/tests-report.py --run-tests` via `ThreadPoolExecutor` while keeping deterministic `GATES` order: local wall-clock dropped `250.24 s → 102.75 s` (**−59%, 2.44× faster**).
- Split `.github/workflows/ci.yml` into 5 parallel `xcode-27` jobs (`scripts-and-lint`, `package-tests-imaging`, `package-tests-core`, `app-debug`, `app-release`) behind the required `ubuntu-latest` `check` aggregator (`if: always()`, strict all-5-success gate).
- Hosted CI wall-clock dropped from **18m 30s** (run `46522246993`) / **16m 27s** (run `46601654965`) to **8m 17s** (run `46606523065`, **−55.2%** vs 18m 30s baseline), preserving SHA-pinned checkout, `permissions: contents: read`, and `--force-resolved-versions`.

---

## 6. Cross-Model Adversarial Review & Phase 3 Security Audit

- **Phase 2 Adversarial Review (`gpt-6.2-sol`, high, fresh context):** Identified 4 findings (translucent background uninitialized raster, `@ObservationIgnored` `PinsModel.hasClickThroughPin`, unbounded 4-corner shadow snapshot allocation, `Int(tx)` trap on huge finite translations). All 4 fixed with regression tests in `9b22221`.
- **Phase 3 Security Audit (`gitleaks` 0 leaks, `trivy` 0 vulns/0 misconfigs/0 secrets, `gpt-6.2-astra` high read-only fresh context):** Identified 5 findings (1 High, 4 Low):
  1. **High:** Opaque gradient / `CGContext.draw` uninitialized raster + silent `CGGradient` failure + `angleDegrees * .pi` overflow → Fixed in `RenderEngine.swift`, `RenderRaster.swift`, `DecodeImage.swift` (zero-init everywhere except deterministic opaque `.solid` fill; `drawBackground` throws `RenderError`; angle reduced mod 360°).
  2. **Low:** `ImportCoordinator.importImage` double `Task.isCancelled` sample → Fixed via single ownership decision (`releaseOnExit`).
  3. **Low:** `DecodeContainerHeaders` accepting malformed/disallowed `PLTE` in truecolor/grayscale PNGs → Fixed fail-closed in `DecodePNGStructure.layout`.
  4. **Low:** `SettingsPrivacyStateMachine.applyRoutineUpdate` able to clear `unverifiedPrivacyChoice` via generic `SettingsStore.update` → Fixed so only explicit `setAutoRedactsSensitiveText` or `resetToDefaults` clears the override.
  5. **Low:** `scripts/verify-tla.py` subprocess timeout / positive stats / hash binding + `SettingsPrivacy.tla` `UnsupportedSchemaPreservesBlob` wired into `.cfg` + `RED-01..04` doc fix → All fixed and re-verified.
- **Dependency advisory note (dormant):** `Sparkle 2.10.1` (`GHSA-gcjm-h3jh-p2vc`) is present in `Package.resolved` but unreachable in Recortia because `SUPublicEDKey` is unprovisioned and `SparkleUpdateService` refuses to instantiate Sparkle without it; upgrade Sparkle before ever provisioning `SUPublicEDKey`.
