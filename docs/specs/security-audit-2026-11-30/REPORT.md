# Recortia v0.17.0 — Six-Phase Security Audit Report (2026-11-30)

## Executive Summary

- **Scope:** Full-repository six-phase, coverage-led security audit covering every layer (`Domain`, `Imaging`, `MacPlatform`, `Features`, `RecortiaApp`, `scripts/`, `project.yml`, entitlements, plists, Sparkle updater, GitHub uploader, FileSink/DragOut, Keychain/HMAC seal, ScreenCaptureKit/AX, PNG/JPEG/HEIC decode & encode, OCR/QR) including all `v0.17.0` parity/optimization slices (`G-01`–`G-11`) over the `v0.16.1` baseline (`f2d3084`).
- **Independent Reviewers:** Cross-model adversarial review (`gpt-6.2-sol` high, read-only Codex sandbox) + independent full-repository static security audit (`gpt-6.2-astra` high, read-only Codex sandbox) + static scanners (`trivy fs` 0/0/0, `gitleaks`, naming scan).
- **Coverage:** **29 coverage units** (`23` baseline units re-verified + `6` new `v0.17.0` trust-boundary units), validated with `validate-coverage-ledger.cjs` (`EXIT 0`).
- **Confirmed Findings:** **7/7 confirmed findings remediated (`SEC-28`–`SEC-34`)** — 0 Critical, 0 High, 4 Medium (`SEC-28`, `SEC-29`, `SEC-30`, `SEC-34`), 3 Low (`SEC-31`, `SEC-32`, `SEC-33`), validated with `validate-findings.cjs` (`EXIT 0`).
- **Prior `v0.16.0` `BLOCK` Resolution:** **FULLY RESOLVED.** Ordinary Automatic Pin now displays a validated, nonactivating **Copy Link** control (`PinPanel` uses `.nonactivatingPanel` for passive pins), `Close All Pins` mid-render sets `pinCreated = false`, and `AppModel` suppresses upload receipts strictly while a live thumbnail or live pin holds the URL (`SEC-30`).
- **Pre-Deploy Verdict:** **PASS** (pending final green `scripts/check.sh`, `scripts/check-release-build.sh`, and bilingual E2E gate on exact release commit).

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
