# Reference Capability & Optimization Audit — 2026-11 (v0.17.0 Spec)

**Status:** Owner-authorized deep gap analysis and implementation contract (2026-11-30).
**Baseline:** `main` at `f2d3084` (v0.16.1, build 32, macOS 26.0 floor, Swift 6.4).
**Evidence boundary:** Static binary and bundle analysis via `rea@6.10.1` (`inspect-plist`, `inspect-macho`, `inspect-binary-hardening`, `decode-interface-builder`) plus `otool -L/-ov`, `nm -m`, `strings`, `xcrun swift-demangle`, and `codesign` on two installed macOS screenshot utilities (**reference utility A** v5.0.4 and **reference utility B** v1.9.3). Neither app was launched, no preferences or containers were read, no code/assets/copy were copied, and all raw outputs remain outside this repository in `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/rea-2026-11/`. Per `AGENTS.md`, competing commercial products are not named here.

---

## 1. Sharpening & First-Principles Analysis

### (1) What a top macOS CoreGraphics/AppKit/Security engineer would do beyond a feature checklist
- **Audit actual `0.16.1` source instead of trusting stale matrices:** `docs/specs/feature-discovery/reference-matrix.md` was last reconciled at `0.11.0`/`0.14.0` and still listed 12+ capabilities as gaps that T2–T6 already shipped (Quick Actions, Automatic Pin, Keep on Top + Click-through, Frozen Selection, Element Snapping, Text-Only Redaction, Colour Formats/WCAG, Framing Recipes/Border/Watermark, Rotate/Flip, Arrowheads/Smoothing, HEIC/Print, Horizontal Scroll, Reopen Closed Capture, Local Diagnostics). Implementing duplicates would create bloat; auditing current source first lets every slice target genuine high-leverage gaps.
- **Close the pre-existing `v0.16.0` security-audit `BLOCK`:** The 2026-11 cross-model adversarial review (`docs/specs/security-audit-2026-11/REPORT.md` §6) identified a pre-existing ADR-006 vs ADR-007 product gap: ordinary Automatic Pin with automatic GitHub upload had no nonactivating surface to expose the validated upload URL, and `AppModel.swift:534` inferred pin success from `!thumbnailHoldsLink` (vulnerable to a narrow `Close All Pins` mid-render race). Fixing this cleanly on `Pin` itself (explicit `pinCreated` outcome + nonactivating validated Copy Link control) closes the only remaining release blocker.
- **Exploit hardware-accelerated Apple Accelerate APIs revealed in Mach-O imports:** Reference utility A links `vImageBoxConvolve_ARGB8888`, while Recortia's #1 remaining performance hotspot (`render_effects_5k`: `396.99 ms` CPU / `3,225 ms` wall / `399.8 MB` peak RAM in `docs/specs/performance-2026-11/results.md`) still runs a scalar 3-pass box filter in Swift. Replacing the blur kernel with `vImageBoxConvolve_ARGB8888` with explicit temp-buffer budget accounting (`kvImageGetTempBufferSize`) and RED-01..04 byte-invariance proofs attacks the biggest remaining compute wall without introducing GPU/Metal state complexity.
- **Cache `SCShareableContent` with a strict short TTL and event invalidation:** Reference utility A caches `SCShareableContent` with creation timestamps (`ContentCache`). Caching it for 2.0 s inside `ScreenCaptureService` and invalidating immediately on display reconfiguration, screen lock, or sleep cuts redundant WindowServer IPC bursts across rapid captures without holding stale window IDs.
- **Enforce strict privacy-first scope:** Every Class-C capability found in the binaries (screen/video/GIF recording, microphone/system audio, camera overlays, keystroke capture, cloud accounts/comments/push, background screenshot archive/indexing, telemetry/crash SDKs, modifying `com.apple.symbolichotkeys`) remains excluded by `AGENTS.md`. Every new visual tool operates exclusively on sanitized rasters or pure `Domain` geometry, preserving `ShareSnapshot` and `RED-01..05`.

### (2) Rawest material examined
- Mach-O load commands (`otool -L`), arm64 Objective-C/Swift class/ivar/method tables (`otool -ov` + `xcrun swift-demangle` — 106 app classes in reference B, 541 app classes in reference A), symbol tables (`nm -m`), filtered binary UI string tables (`strings`), code-signing entitlements (`codesign -d --entitlements`), and REA JSON evidence bundles (`inspect-plist`, `inspect-macho`, `inspect-binary-hardening`, `decode-interface-builder`).
- Current Recortia source at `f2d3084` (`Domain`, `Imaging`, `MacPlatform`, `Features`, `RecortiaApp`) and the Release interleaved A/B benchmark harness (`docs/specs/performance-2026-11/bench/` + `ab.py`).

### (3) Specific methods and tools
- Static extraction: `rea@6.10.1`, `otool`, `nm`, `strings`, `xcrun swift-demangle`, `codesign`.
- Implementation: Test-first Swift 6.4 strict concurrency, pure `Domain` value geometry, `Accelerate/vImage` (`vImageBoxConvolve_ARGB8888`), CoreGraphics `.multiply` blending, Vision `TextLineRegions` reuse, optional `...Choice` preference keys preserving legacy Codable blobs and HMAC seals.
- Performance proof: Interleaved Release A/B (`ab.py` over `bench`) recording `getrusage` CPU, `ContinuousClock` wall time, `proc_pid_rusage` peak physical RAM, output bytes, and deterministic SHA-256 digests.
- Independent verification: Cross-model adversarial review (`gpt-6.2-sol` / `claude-opus-5-5` high, read-only fresh context) + full six-phase coverage-led `security-audit` (`findings.json` + `coverage-ledger.json` schema validators) + `mneves-security` pre-deploy verdict.
- Repository gates: `scripts/check.sh`, `scripts/check-release-build.sh`, bilingual `scripts/e2e.sh --lang all`, `scripts/release.sh`.

### (4) External falsifiable proof & residual failure modes
- **What proves correctness:**
  1. `RED-01..05` secret-pair pixel tests proving two documents differing only under a secure mask produce **bit-identical** exports across `vImage` blur, Background-Matched Erase, Auto-Trim, Edge Ruler, Multiply/Text-Snap Highlighter, Framing Alignment/Inset, Retina 1× Downscale, and Pin Reopen.
  2. Interleaved Release A/B benchmark proving measurable CPU/wall speedup on `render_effects_5k` with zero RAM budget violation (`≤ 384 MiB` render / `≤ 512 MiB` workflow) and zero regression on all other 18 scenarios.
  3. `ArchitectureBoundaryScanTests` (pure `Domain`, zero crashers/`NSScreen.main`, `NSApp.activate` & `FilePanelPresenter` boundaries), `ShareSnapshotConstructionTests`, `MaskingAdmissionTests` (every new public `EditorModel` method driven while masking is pending), localization specifier parity (`en` & `pt-BR`), and bilingual E2E (`ChromeAppearance` dark luminance ≤ 0.10, toolbar 980 pt visibility, `SpacePolicy`, `AppPresence`).
  4. Zero surviving P0/P1 findings in fresh-context cross-model adversarial review and zero unaddressed confirmed vulnerabilities in the six-phase security audit.
- **What could falsify it:**
  - Any secret pixel leaking through Background-Matched Erase perimeter sampling, Auto-Trim edge detection, Edge Ruler scanning, Framing Inset auto-color sampling, or `vImageBoxConvolve` edge extension.
  - Any legacy preference blob failing decode or triggering false `.unverifiedConsent`.
  - Any toolbar overflow at 980 pt width or dark-chrome luminance regression.
- **Meaningful failures that remain after automated verification:**
  - Physical multi-display mixed-DPI capture, macOS 26.0 host runtime (build Mac is 27.3), VoiceOver/IME manual qualification, physical multi-account APFS/exFAT/SMB `FileSink` verification, and dormant Sparkle EdDSA verification (`SUPublicEDKey` absent).

### 5-Year Architectural Hindsight
1. Keeping `vImageBoxConvolve_ARGB8888` CPU/NEON-based on `RenderRaster` avoids Metal context/driver nondeterminism and preserves headless CI testing while capturing the vast majority of Apple Silicon acceleration.
2. Modeling Background-Matched Erase as `CosmeticObfuscation.Style.erase` (never a `SecureMask`) keeps the FR-06 privacy boundary unmistakable for users and auditors 5 years out.
3. Using optional keys on `Preferences`, `Presentation`, and `Annotation.Kind` guarantees forward/backward schema stability without brittle migration tables.
4. Fixing the Automatic Pin upload link directly on `Pin` (nonactivating Copy Link + explicit `pinCreated` flag) resolves the ADR-006/ADR-007 tension permanently instead of carrying a release waiver forever.

---

## 2. Scoped Capabilities & Optimizations (0.17.0)

| ID | Track | Capability / Optimization | Reference Signal | Contract / Invariant Guard |
|---|---|---|---|---|
| **G-01** | 1 | **`vImageBoxConvolve_ARGB8888` Blur Acceleration** | Ref A `nm -m` (`vImageBoxConvolve_ARGB8888`) | Explicit `kvImageGetTempBufferSize` in `RenderEngine.checkBudget`, `RED-01..04`, Release A/B proof |
| **G-02** | 1 | **Background-Matched Cosmetic Erase (`CosmeticObfuscation.Style.erase`, tool `e`)** | Ref B `ObjConceal.fillMode` | Strictly cosmetic (`isCosmetic == true`), runs after secure masks on sanitized raster, pinned cosmetic warning |
| **G-03** | 1 | **Auto-Trim Uniform Margins (`AutoCrop`)** | Ref B `clickAutocrop` | Reads sanitized base raster only, minimum 16×16 guard, reversible single undoable crop |
| **G-04** | 1 | **Smart Edge-to-Edge Pixel Ruler (`EdgeRuler`)** | Ref B edge-ruler (`sensitivity`, `vertical`) | Scans sanitized base raster only, respects `pointPixelScale` (px/pt), click-to-measure + drag-to-measure |
| **G-05** | 1 | **TTL-Bounded `SCShareableContent` Cache** | Ref A `ScreenCaptureKit.ContentCache` (`content`, `creationDate`) | 2.0 s monotonic TTL, invalidated on display change / lock / sleep / explicit refresh |
| **G-06** | 2 | **Canvas Object Smart Alignment Guides (`CanvasSnapping`)** | Ref A `ANSnappingController` (`lineLayerX`, `lineLayerY`) | Pure `Domain` 6 pt threshold, ⌘ bypasses snap, transient canvas-only guides never exported |
| **G-07** | 2 | **Highlighter Multiply Blend + Opt-In Text-Line Snap** | Ref A `ANHighlighter` (`multiplyBlendingMode`, `shouldSnapToText`) | `.multiply` blend keeps dark text crisp; opt-in snap reuses sanitized `TextLineRegions`, masking-pending gated |
| **G-08** | 2 | **Framing 9-Position Alignment & Inset Mat** | Ref A `ANAlignmentSelector`/`inset`/`insetColor`, Ref B `slideInset` | Optional `Presentation` fields (`alignment`, `inset`), auto edge-color samples sanitized raster only |
| **G-09** | 2 | **Step Counter Starting Number & Outlined Style** | Ref A `ANCounterController.startingNumber`, `ANCounter.style`, Ref B `ObjCounter.style` | Optional `Annotation.StepStyle` (default `.filled`), starting number `1...999`, Renumber from N |
| **G-10** | 3 | **Pin Reopen in Editor + 50%/100%/200% Zoom + Validated Upload Link** | Ref B `PinViewController` (`btnEdit`, `menu50/100/200`) + Audit `BLOCK` closure | Reopen registers sanitized pin pixels only; explicit `pinCreated` outcome + `ExternalLinkPolicy.canOpen` gate; nonactivating Copy Link |
| **G-11** | 3 | **Retina 2× → 1× Export Downscale + Quick Actions Timeout + Editor Keep-on-Top + Tall Multi-Page Print** | Ref B `cbDownscale`, `ddlThumbnailClosing`, `cbAlwaysOnTop`; Ref A `MultiPageImageView` | Optional `...Choice` prefs preserving seals; `ShareSnapshot` unchanged; `SwitchableAtAnyLevel` on Editor; paginated PNG print |

---

## 3. Explicitly Excluded (Class C & Blocked ADRs)

- **Class C (excluded by `AGENTS.md`):** Screen/video/GIF recording, microphone/system audio, camera overlay, keystroke display, cloud accounts/comments/push, automatic background screenshot history/indexing, telemetry/crash SDKs, modifying macOS `com.apple.symbolichotkeys`, reading system desktop wallpaper files.
- **Previously parked ADRs (unchanged until owner manual desktop spikes/signatures):** ADR-011 (App Intents / URL scheme), ADR-012 (Share extension), ADR-013 (Editable project files), ADR-014 (S3 upload provider).


## 3. Verification Record (2026-11-30)

- **Code head:** `c16382f`; **test/CI head:** `d30d444`; PR #55.
- **Hosted gate PASS:** CI run 46518735604 ran `scripts/check.sh --unsigned` (1,205 package tests in
  195 suites, 12/12 gate tests, format lint, project freshness, unsigned Debug builds, 868/868
  pt-BR strings, E2E launch isolation) and `scripts/check-release-build.sh` (unsigned Release
  builds, zero test-only markers, updater plist contract). Log:
  `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/rea-2026-11/ci-46518735604.log`.
- **Blur benchmark:** `vImageBoxConvolve_ARGB8888` `24.76 ms` → `12.33 ms` CPU (2.01×, −50.2%),
  deterministic, maximum 1 LSB from the separable 1D reference over the 1600×900 3-pass case.
- **Budget reconciliation:** the old magnifier estimate (3× area) was replaced by one magnified
  plane plus the effect's real scratch. Two budget tests were recalibrated to keep proving the
  384 MiB refusal with correct numbers.
- **G-06 regressions found by CI:** three exact-geometry tests (mask handle band, zoom invariance,
  sub-pixel mask-preserving move) now bypass magnetic snapping with Command, because those tests
  measure geometry/mask contracts rather than snapping. The snap feature itself is covered by
  `canvasSnappingAndCommandBypass`.
- **Not run:** bilingual native E2E, physical multi-display/Spaces/TCC/IME/VoiceOver, HEIC/print
  physical output, Sparkle provisioning, notarization, release, installation. A local full gate
  attempt is recorded as environment-blocked by host swap, not as a pass.
