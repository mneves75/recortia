# Deterministic rules vs. on-device LLM audit (2026-12-27)

Follow-up to [rules-or-model.md](../hillclimb-2026-12-24/rules-or-model.md). Evaluates both directions across Recortia's macOS 26/27 codebase:
1. Where deterministic rules might be over-engineered and better replaced by an optional on-device model (e.g., Apple `FoundationModels` on macOS 26+).
2. Where a probabilistic model would be unsafe or inferior to deterministic code (resisting the bias to replace exact invariants with nondeterminism).

## 1. Deterministic code evaluated for optional LLM replacement

| Component | Size / Scope | Verdict | Rationale |
|---|---|---|---|
| `SensitiveText.swift` (emails, phones, cards, AWS/JWT/Bearer credentials) | ~1,406 lines | **Keep deterministic** | Security boundary (`RED-01..05`). Must guarantee identical masking on identical pixels, run offline with Apple Intelligence disabled, preserve sub-millisecond pre-filter cost, and have exhaustive proof tests. A missed secret is a silent leak. |
| Natural-language PII suggestions (names, street addresses, free-form medical/legal notes) | Not implemented | **Optional LLM candidate (`FoundationModels`, opt-in review only)** | No deterministic regex cleanly separates "Marcus Neves" from UI labels. An on-device model could *propose* highlight regions for explicit user confirmation — **never** as the sole gate before export, and **never** required offline. |
| `FilenameTemplate.swift` | 1 file | **Keep deterministic** | Users sort/archive by exact template tokens (`{date}`, `{app}`, `{seq}`). Nondeterministic naming breaks predictability and scripts. |
| Human-readable capture slug / alt-text / Accessibility description suggestions | Not implemented | **Optional LLM candidate (`FoundationModels`, opt-in)** | Low-stakes user-facing copy where nondeterminism is acceptable and user-editable. Must stay off by default and strictly respect `ShareSnapshot` (never send unredacted pixels or text off-device; on-device only). |
| `QRBitstream.swift` / `QRDecoder.swift` / `QRPayloadClassifier.swift` | ~3 files | **Keep deterministic** | Exact ISO/IEC 18004 bitstream decoding and untrusted-URL scheme classification (`http`/`https` warning gate). Any hallucinated byte or URL breaks security. |
| `DecodePNGDirect.swift` / `DecodeContainerHeaders.swift` / `ExportEncoder.swift` | ~3 files | **Keep deterministic** | Binary parsing with strict inflation-bomb (`SEC-43`) and EXIF/orientation invariants. Streaming box filter cut 5K thumbnail delta RAM by 98.0% (50.4x) deterministically. |
| `ScrollMatcher.swift` / `ScrollStitcher.swift` | ~1,144 lines | **Keep deterministic** | Pixel-exact seam alignment and monotonic overlap decisions. Errors are immediately visible. |
| `ElementSnapping.swift` / `CanvasSnapping.swift` | 2 files | **Keep deterministic** | Pointer-rate interactive snapping (60–120 Hz); LLM latency is orders of magnitude too slow. |
| `EditorInspector*` / `ColorFormat.swift` | 6 files | **Keep deterministic** | Exact CSS/SwiftUI/UIKit/AppKit/Android/OKLCH formatting and live controls. |
| Text recognition (OCR) | Apple Vision (`VNRecognizeTextRequest`) | **Already a model** | Right fit: perceptual task with deterministic post-processing (`SensitiveText.wholeTokens`). |

## 2. Automation & tooling evaluated for the opposite direction (LLM -> deterministic code)

| Previously manual / agentic | Deterministic owner now |
|---|---|
| Checking editor/window leaks after refactors | Permanent bilingual E2E scenario `window-release` (`0d24426`) |
| Checking `LibraryThumbnail`, `LibraryArchive`, and `EditorMaskingLifecycle` match TLA+ specs | `everystate conform` Swift conformance tests + `verify-tla.py` (14/14 specs, 0 unverified hand-checks) (`aaf1c9c`) |
| Measuring 5K PNG thumbnail and 12-frame stitch RAM deltas | Verified by one-off release benchmark recorded in `decision.tsv` (`T2-01..03`; not executed as RSS assertions in CI). Functional/SEC-43/EXIF/concurrency guards live in `ThumbnailAndStitchTests.swift`, `LibraryStitchExporterTests.swift`, and `LibraryConcurrencyTests.swift` |
| Detecting slow static scans or serial script suites | Pre-compiled regex scans (`17.0x`) + parallel `test-doctor.py` (`5.9x` suite speedup) (`de3bf7c`) |
| Enforcing `0.29.1` Library-copy error reporting after permission flip | Deterministic `LibraryCopyPermissionState.permissionDeniedReported` + `shouldReportLibraryCopyFailure` regression (`aaf1c9c`) |
| Keeping `EditorInspectorView.swift` navigable | Split 2,105 LOC monolith into 5 cohesive section files (`EditorInspector{View,FormatSections,Controls,PixelSections,ImageSections}.swift`) |

## 3. Decision

Add **zero** LLM runtime dependencies in `0.30.0`. Every existing deterministic component sits on a pixel-exact, security, interactive-latency, or binary-safety boundary where nondeterminism is strictly worse. Future optional `FoundationModels` adoption should start only with user-triggered, post-redaction, on-device suggestions (alt-text or advisory name/address highlights).
