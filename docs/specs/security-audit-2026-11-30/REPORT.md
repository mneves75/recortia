# Recortia v0.17.0 — Six-Phase Security Audit Report (2026-11-30)

## Executive Summary

- **Scope:** Full-repository six-phase, coverage-led security audit covering every layer (`Domain`, `Imaging`, `MacPlatform`, `Features`, `RecortiaApp`, `scripts/`, `project.yml`, entitlements, plists, Sparkle updater, GitHub uploader, FileSink/DragOut, Keychain/HMAC seal, ScreenCaptureKit/AX, PNG/JPEG/HEIC decode & encode, OCR/QR) including all `v0.17.0` parity/optimization slices (`G-01`–`G-11`) over the `v0.16.1` baseline (`f2d3084`).
- **Independent Reviewers:** Cross-model adversarial review (`gpt-6.2-sol` high, read-only Codex sandbox) + independent full-repository static security audit (`gpt-6.2-astra` high, read-only Codex sandbox) + static scanners (`trivy fs` 0/0/0, `gitleaks`, naming scan).
- **Coverage:** **29 coverage units** (`23` baseline units re-verified + `6` new `v0.17.0` trust-boundary units), validated with `validate-coverage-ledger.cjs` (`EXIT 0`).
- **Confirmed Findings:** **7/7 confirmed findings remediated (`SEC-28`–`SEC-34`)** — 0 Critical, 0 High, 4 Medium (`SEC-28`, `SEC-29`, `SEC-30`, `SEC-34`), 3 Low (`SEC-31`, `SEC-32`, `SEC-33`), validated with `validate-findings.cjs` (`EXIT 0`).
- **Prior `v0.16.0` `BLOCK` Resolution:** **FULLY RESOLVED.** Ordinary Automatic Pin now displays a validated, nonactivating **Copy Link** control (`PinPanel` uses `.nonactivatingPanel` for passive pins), `Close All Pins` mid-render sets `pinCreated = false`, and `AppModel` suppresses upload receipts strictly while a live thumbnail or live pin holds the URL (`SEC-30`).
- **Pre-Deploy Verdict:** **SOURCE GATE PASS on `d30d444`** — hosted CI run
  [46518735604](https://github.com/mneves75/recortia/actions/runs/46518735604) ran
  `scripts/check.sh --unsigned` and `scripts/check-release-build.sh` green (1,205 package tests in
  195 suites, 868/868 pt-BR strings, unsigned Debug and Release builds, test-only scan). Bilingual
  native E2E and physical qualification were **not** run; no deploy, tag or release was performed.
  This verdict is a source gate, not a release authorization.

## Findings Summary (`SEC-28`–`SEC-34`)

| ID | Severity | Status | Summary | Primary Files |
|---|---|---|---|---|
| `SEC-28` | Medium | **Fixed & Verified** | Pin reopen TOCTOU across concurrent secure-mask invalidation | `PinsModel.swift`, `AppModel.swift` |
| `SEC-29` | Medium | **Fixed & Verified** | Unverified preferences disabling auto-redaction + silent resealing on routine edit | `SettingsStore.swift`, `QuickActionsModel.swift`, `AppModel.swift` |
| `SEC-30` | Medium | **Fixed & Verified** | Close All Pins after insertion suppressing confirmed GitHub upload receipt + Copy Link focus | `AppModel.swift`, `PinPanels.swift` |
| `SEC-34` | Medium | **Fixed & Verified** | Subimage parent-buffer origin assumption in `RenderRaster`/`TextLineRegions`/`EdgeRuler` + RGBX alpha | `RenderRaster.swift`, `EdgeRuler.swift`, `TextLineRegions.swift` |
| `SEC-31` | Low | **Fixed & Verified** | In-flight `ScreenCaptureService` query repopulating invalidated 2s window-list cache | `ScreenCaptureService.swift` |
| `SEC-32` | Low | **Fixed & Verified** | Magnified Erase/Blur understating 384 MiB render budget cap | `RenderEngine.swift`, `RenderEffects.swift` |
| `SEC-33` | Low | **Fixed & Verified** | System sleep leaving Quick Actions capture alive when timeout is set to Never | `AppModel.swift` |

## Remaining Operational / Physical `needs_validation` Items

See `NEEDS-VALIDATION.md` for runtime items that require physical desktop/external environment qualification rather than source fixes (sandboxed drag-receiver confinement, SMB/exFAT filesystem edge cases, CI runner isolation, and Sparkle active-key update verification once `SUPublicEDKey` is provisioned).


## Verification Record (2026-11-30)

- **Code head:** `c16382f` (parity + audit), **test/CI head:** `d30d444` (three exact-geometry
  regressions where the new G-06 guides changed moves now use the documented Command bypass).
- **Hosted gate:** CI run 46518735604, `scripts/check.sh --unsigned` and
  `scripts/check-release-build.sh`, both exit 0. Gate evidence:
  `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/rea-2026-11/ci-46518735604.log`.
- **Targeted suite:** 32 parity/security tests across Domain, Imaging, MacPlatform and Features
  passed locally on `c16382f`, including G-01, G-05, G-06, G-10, RED-01 and the render budget.
- **Benchmark:** Release `-O` interleaved blur: `24.76 ms` → `12.33 ms` CPU (2.01×), deterministic,
  maximum 1 LSB from the separable reference (the unit oracle allows 2 LSB).
- **Environment note:** a full local gate was stopped in `ScrollCalibrationTests.heldOutValidation`
  after 66 minutes wall / ~5 minutes CPU because the shared host held 28 GB of swap. That run is
  neither a pass nor a failure; the hosted runner is authoritative.
- **Not run:** bilingual native E2E, physical multi-display/Spaces/TCC/IME/VoiceOver checks,
  external-volume FileSink checks, Sparkle key provisioning, notarization, installation.

## Follow-Up Multi-Reviewer Hardening (2026-12-01)

Four additional read-only Codex security reviewers audited `ba5a076` alongside commit `31e5582`, surfacing 8 additional hardening fixes remediated and regression-tested on `feat/reference-parity-0-17-0`:

1. **`SettingsStore` sealed invalid/future preferences (Medium):** `unverifiedPrivacyChoice` now activates whenever `loadIssue != nil` while a stored or active seal exists, keeping `autoRedactsSensitiveTextEffective == true` and blocking resealing across `.corrupted` and `.unsupportedSchema`.
2. **`LiveAutoScroll` + `ScrollSessionModel` preference revocation race (Medium):** `LiveAutoScroll.step` rechecks `automaticScrollingEnabled` right before `created.start()` and `scroller.scroll(...)`, and `ScrollSessionModel.autoStep` rechecks it after awaiting to fall back to `.manual`.
3. **`AppModel` sleep export cancellation (Medium):** `.sleeping` now calls `cancelPendingAutomaticExports()` and `features.export.cancel()`, matching `.screenLocked`.
4. **`DecodePNGStructure` `IEND` boundary (Low):** Requires zero-length `IEND` payload and truncates `decodableBytes` at the end of `IEND` so trailing bytes never reach ImageIO.
5. **`ImageInput.readPasteboard` TIFF pre-fetch rejection (Low):** Checks advertised `.tiff` type without fetching TIFF bytes (verified with a lazy `NSPasteboardItemDataProvider`) and enforces `ImportLimits` immediately on PNG/JPEG reads.
6. **AX child and scrollbar PID binding (Low):** `LiveInterfaceElements` verifies `AXUIElementGetPid` on every returned child element, and `LiveAutoScroll.queryIsAtEnd` verifies `AXUIElementGetPid` on the returned scrollbar element.
7. **`scripts/xcodegen.sh` warm-cache verification (Low):** Stores the verified archive in `bin/.xcodegen.zip` and re-verifies the pinned `TOOLCHAIN.json` SHA-256 and unpacked file contents before every warm execution.
8. **`scripts/release.sh` signing identity + DMG verification (Regression fix after `31e5582`):** Preserves `31e5582`'s exact advertised `origin/main` check while restoring `TeamIdentifier=Q96FUTC5G8`, `Authority=Developer ID Application:`, `codesign --verify --strict --verbose=2 "$dmg"`, and the corresponding contract tests in `scripts/test-release-contract.py`.
