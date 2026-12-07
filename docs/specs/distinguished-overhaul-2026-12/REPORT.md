# Recortia Distinguished Overhaul Report (2026-12)

Integrated branch: `feat/distinguished-overhaul-2026-12` (version `0.20.0`, build `36`, branched from `origin/main` `4d5c43b`).

## 1. Clean-Room 4-Repo Source Audit & Features (PR #73)
Read-only audit of `sw33tlie/macshot` (GPL-3.0), `duongductrong/Snapzy` (BSD-3-Clause), `lzhgus/Capso` (MIT), and `takeflow-oficial/takeshot` (AGPL-3.0). All Recortia implementations are 100% clean-room MIT Swift code adhering strictly to Recortia's privacy-first macOS 26+ mission:
- **Opt-in Payment Card & Credential Detection (`SensitiveText.swift`):** Luhn + issuer-prefix validated `.paymentCard` and bounded `.credential` patterns (AWS, GitHub, Stripe, Slack, `sk-proj`/`sk-ant`, JWT, `Bearer`) behind O(1) ASCII pre-filters; `defaultCaptureKinds = [.email, .phone]` preserved for FR-06 backward compatibility.
- **Blurred Capture Framing Backdrop (`Document.swift`, `Framing.swift`, `RenderEngine.swift`, `EditorInspectorView.swift`):** Document-scoped `Presentation.Background.blurredCapture` computed strictly from post-mask sanitized pixels (`<= 64 px` downscale + 3-pass blur + dark scrim), excluded from `UserDefaults` (`validSavedFraming`), verified by `RED-01` non-leak test.
- **Frozen-Selection Boundary Snap & Color Copy (`BoundarySnap.swift`, `RegionOverlay.swift`):** `S` tightens a frozen selection onto high-contrast interior edges; `C` copies the pixel `#RRGGBB` hex under the pointer and dismisses.
- **Locked Click-Through Pin Hover-Fade (`PinPanels.swift`):** Locked click-through pins fade to `alpha = 0.08` while hovered and restore cleanly on leave, unlock, close, or capture suspend/restore.
- **Sanitized Multi-Page Library PDF Export (`LibraryPDFExporter.swift`, `LibraryModel.swift`, `FilePanelPresenter.swift`, `LibraryView.swift`):** Metadata-free multi-page PDF export from the opt-in sanitized Local Library (`openat` pinned dirfds, `ImageDecoder.decode`, `maxPages = 100`, `maxTotalPixels = 200_000_000`, `autoreleasepool`, `PDFDocument` `/Info` scrubbing, volume-aware `POSIXFileSystem.save` with `.leftover(name:)` reporting).

## 2. CI Speedup & Flake Elimination (PR #71)
- `ScrollCalibrationTests.swift`: Parallelized 36 held-out seeds via `withTaskGroup` (**79.738s -> 6.748s locally, 11.82x faster, -91.5%**, identical metrics).
- `FileSinkVolumeTests.swift`: Pooled 1 lazily mounted sparseimage per format (`exFAT`, `fat32`) per process with per-test subdirs and 3x transient `hdiutil` retry (**61.307s -> 1.840s locally, 33.32x faster, -97.0%**).
- `.github/workflows/ci.yml`: Added SHA-pinned `actions/cache@v4.3.0` for pinned XcodeGen and SwiftPM checkouts.
- `scripts/verify-tla.py`: Fixed `everystate` 0.4.6 CLI flags (`-json -config`).

## 3. Empirical 19-Scenario Release `-O` Performance Hillclimb (PR #75)
Interleaved A/B benchmark (`docs/specs/performance-2026-11/ab.py`) against frozen base `4d5c43b`, **19/19 bit-exact SHA-256 matches** (5 kept hypotheses, 9 empirically reverted):
- `github_upload_payload_8m`: **-27.8% CPU, -27.7% wall, -10.1 MB RAM** (H1 single-buffer LUT Base64).
- `export_jpeg_5k`: **-16.0% CPU / -15.9% wall**; `export_heic_5k`: **-14.5% CPU / -8.5% wall** (H14 skip duplicate `AlphaScan` via `knownOpaque`).
- `export_auto_batch_5k`: **-9.7% CPU / -8.8% wall / -71.2 MB RAM** (`321.3 -> 250.1 MB`) (H10+H14).
- `export_png_photo`: **-69.7 MB RAM (-35.6%: `195.9 -> 126.2 MB`)** (H4+H10).
- `export_png_5k`: **-57.1 MB RAM**; `render_effects_5k`: **-56.3 MB RAM** (H10 direct 1:1 single-layer render).
- `decode_png_5k`: **-5.1% CPU / -28.6 MB RAM** (H8 uninitialized output buffer + SIMD32 `Up` unfilter).

## 4. Explicit Domain State Machines, 10 TLA+ Specs & Trace Conformance (PR #74)
- Extracted 4 pure-`Domain` state machines (`ClosedCaptureSlotStateMachine`, `QuickActionsStateMachine`, `CaptureFreezeStateMachine`, `QuitAfterLastWindowStateMachine`), fixing 2 spurious early-wakeup timer bugs in `ClosedCaptureSlot` and `QuickActionsModel`.
- Expanded `specs/tla/` to **10 TLA+ specs**: **1,956,589 generated / 163,597 distinct states, 0 errors** on both `everystate 0.4.6` and `TLC`.
- Added `--conform` to `scripts/verify-tla.py` and `StateMachineConformanceTests.swift`: **27/27 randomized Swift execution traces conform** via `everystate conform -trace`.
- Added deterministic `SplitMix64` property tests strictly targeting functions with `cccc` cognitive complexity `> 5` or regular expressions; pruned 2 pure duplicate state-machine tests via `mneves-prune-tests`.

## 5. GitHub Pages Website Optimization (`gh-pages`, PR #72)
- Reduced wire bytes by **-66.66% to -66.69%** (e.g., `11,391,178 -> 3,797,679 B` pt-BR; two-pass H.264 MP4s `10.8 -> 3.4 MB`; compressed posters with `fetchpriority="high"` preload; resized bento WebPs).
- Eliminated all layout shifts (`CLS = 0.0000` at 1440x900 and 400x860 on slow 1.6 Mbps / 120 ms with cache disabled across load + interactions): compositor-only `transform: translateX(var(--v))`, CSS grid sizers for stateful buttons, explicit `width`/`height`, `tabular-nums`, `content-visibility: auto` on below-the-fold sections, and `light-dark()` with media-query fallback.
- Verified **101/101** `SITE_DIR=.. node _test/e2e.mjs` checks passing.

## 6. Six-Phase Security Audit & Remediation (`docs/specs/security-audit-2026-12-06/REPORT.md`)
Strict 20-agent `standard`-profile audit across all 48 changed/new files (`PASS: 5 findings valid`, `PASS: 10 coverage units valid`):
- **SEC-43 (`medium`, fixed):** `LibraryStore.loadThumbnail` now validates all files through `ImageDecoder.decode` + pinned `openat` dirfds (`O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`) instead of passing raw bytes to ImageIO.
- **SEC-44 (`low`, fixed):** `LibraryPDFExporter.renderPDF` strips Quartz `/Info` metadata (`/Producer`, `/CreationDate`, `/ModDate`) via `PDFDocument.documentAttributes = [:]`, verified empty in `LibraryPDFExporterTests`.
- **Phase-3 confirmed (`medium`, fixed):** `LibraryPDFExporter.export` delegates file publication to `POSIXFileSystem.save` (pinned dirfd; `0700` ACL-cleared stage + `renameatx_np` on volumes enforcing owners and exclusive rename/swap; exclusive direct write or staged `renameat` + read-back + `.leftover(name:)` on fallback volumes) and shares pinned `openat` reads with `LibraryStore`.
- **`needs_validation` (`AppModel.archiveToLibraryIfEnabled`, fixed):** Tracked in `pendingAutomaticExports` and `automaticExportsInFlight` with post-await `!Task.isCancelled`, `!editor.isClosed`, `!editor.isMaskingPending`, and `editor.session.accepts(snapshot)` checks.
- **Hardening fixed:** Aligned SIMD `memcpy` in `DirectPNGEncoder.encodeRGB24`, hover-fade recovery across capture suspend/restore in `PinPanels.swift`, `.paymentCard` trailing punctuation lookahead (`rightEdge`), `verify-tla.py` spec name regex + `--force-resolved-versions` + full JSONL event check, and split synthetic JWT test fixture (`gitleaks` 0 hits).
