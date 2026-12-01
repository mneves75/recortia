# Recortia 0.17.0 — Security Audit Revalidation and Hardening (2026-12-01)

## Executive summary

- **Target:** `feat/reference-parity-0-17-0`; pre-fix code `31e5582`, remediation `5a41973`
  plus the protocol-conformer repair `6c1d70f`. The code is the `0.17.0` build 33 candidate.
- **Profile:** standard, source-only. The host cannot enforce the audit sandbox (no network
  namespace on Darwin, writable git common directory, no enforced CPU/memory cap), so no target
  code was executed as audit evidence. Runtime-only claims remain `needs_validation`.
- **Coverage:** 34 units (29 prior units revalidated plus 5 new `0.17.0` units), four reconnaissance
  reviewers and seven independent hunters. The prior `SEC-28`–`SEC-34` fixes were re-read and
  remain in place.
- **Result:** 8 hardening findings (`SEC-35`–`SEC-42`) fixed with regression tests — 3 medium,
  5 low. No open critical or high finding. The 2026-11-30 report records the companion four-reviewer
  follow-up; this run adds the 34-unit revalidation and the two runtime residuals.

## Findings (all fixed)

| ID | Severity | Fix | Regression |
|---|---|---|---|
| `SEC-35` | Medium | `SettingsStore` sets `unverifiedPrivacyChoice` whenever `loadIssue != nil` while a stored/active seal exists, so corrupted or future-schema blobs cannot disable automatic masking or be resealed. | `invalidSealedPreferencesFailClosedOnMasking` |
| `SEC-36` | Medium | `LiveAutoScroll` rechecks `automaticScrollingEnabled` before creating/posting a step; `ScrollSessionModel` rechecks after the awaited step and falls back to manual. | `revokingAutomaticScrollingMidStepFallsBackToManual` |
| `SEC-37` | Medium | `.sleeping` now cancels pending automatic exports and the export coordinator, matching `.screenLocked`. | existing sleep/lock lifecycle tests |
| `SEC-38` | Low | `DecodePNGStructure` requires a zero-length `IEND` and truncates `decodableBytes` at its end, so trailing chunks never reach ImageIO. | `pngIENDZeroLengthAndTrailingTruncation` |
| `SEC-39` | Low | `ImageInput.readPasteboard` rejects TIFF-only clipboards from advertised types without materializing TIFF bytes, and enforces `ImportLimits` on PNG/JPEG immediately. | `jpegThenTIFF` (lazy provider materialization 0) |
| `SEC-40` | Low | AX child elements and scrollbar elements are rechecked with `AXUIElementGetPid` against the expected owner PID before use. | existing AX walk/scroll tests |
| `SEC-41` | Low | `scripts/xcodegen.sh` keeps the pinned zip beside the cached binary and re-verifies its SHA-256 and every unpacked file before execution. | XcodeGen wrapper tests (tampered cache refused) |
| `SEC-42` | Low | `scripts/release.sh` restores TeamIdentifier/Authority checks and `codesign --verify --strict` on the DMG after the `31e5582` release-contract port. | `test_release_verifies_source_binary_check_team_authority_and_dmg_signature` |

`SEC-42` is a regression introduced by the release-contract hardening port in `31e5582`; it is fixed
before the tag. `SEC-35`–`SEC-41` are the eight fixes in the 2026-11-30 follow-up section, now
independently re-read and regression-tested.

## Coverage

- Prior units revalidated: import/decode bounds, PNG/HEIC/JPEG allowlists, `DirectPNGEncoder`,
  render budget, subimage byte readers, canvas privacy cache, pins/reopen, automatic pin receipt,
  GitHub upload, Sparkle, preferences/HMAC, `FileSink`/`DragOut`, release scripts, lock/sleep,
  capture cache, frozen selection, scrolling state machine, AX/SCK, QR links, OCR lifecycle.
- New units: canvas snapping, Auto-Trim, tall-capture print, `ShareSnapshot` delivery, and
  highlighter text-line privacy. All are covered by source traces; no new boundary violation was
  found. Canvas snapping was completed by reading `EditorGeometry` and `EditorModel.setFrame`:
  snapped frames go through the same finite/valid/non-zero admission, so the residual is owner
  self-impact, not a trust boundary.

## Runtime residuals (`needs_validation`)

1. A sandboxed drag receiver can name an out-of-container `writePromiseTo` URL, and Recortia is
   unsandboxed. AppKit's receiver confinement is the deciding runtime fact (prior `SEC-23`); content
   is still sanitized, writes never replace, and no symlink is followed.
2. Simultaneous Keychain save+remove failure while rotating the preference seal (`SEC-25`).
3. CI runner isolation, branch/tag rulesets and GitHub Pages settings (`SEC-26`).
4. Physical APFS/exFAT/SMB `FileSink` ownership behavior and live Space/TCC checks (`SEC-27`).
5. Sparkle active-key update verification; the shipping `Info.plist` still omits `SUPublicEDKey`.

## Verification

- Release contract: 17 tests pass (1 optional skip); release binary scan: 17; XcodeGen wrapper: 9.
- Swift targeted tests: 31 pass, including the new settings, PNG, pasteboard and scroll tests.
- `swift format lint --strict` on the changed Swift files: pass.
- Debug builds of `Recortia` and `RecortiaE2E` (unsigned, `CODE_SIGNING_ALLOWED=NO`): both
  `BUILD SUCCEEDED` on `6c1d70f`.
- Hosted CI is the authoritative full gate for `6c1d70f`; it runs `scripts/check.sh --unsigned` and
  `scripts/check-release-build.sh`.
- Not run: bilingual native E2E and physical display/Spaces/TCC/IME/VoiceOver/external-volume checks
  (host load and unattended console), macOS 26.0 host, notarization, Sparkle key provisioning.
