# Recortia Security Audit Report — 2026-11 (v0.16.1 Candidate)

## 1. Run Profile, Scope, and Execution Boundary

- **Audit Profile:** Full six-phase coverage-led source security audit + post-remediation cross-model adversarial review (`gpt-6.2-astra`, `reasoning effort: high`, OpenAI Codex v0.172.0, `sandbox: read-only`, 4 verification rounds).
- **Audited Baseline Source Ref:** `main` at `ad980f514f734c557e00ecc0664885056bb988f3` (v0.16.0, build 31).
- **Remediated Candidate Source Ref:** `162ec5b495e10b24f12518a7faf06e4d1f88b9ba` (tree `0c1ed49beca0f44029269a0290b02dd5c051f589`) plus bench literal hygiene commit `939e5e3`.
- **Execution Boundary:** Sandboxed source-and-local-only analysis and synthetic regression tests. Zero live external network endpoints, real screenshots, personal Keychain items, or deployed production GitHub/Sparkle infrastructure were contacted.
- **Prior-Run Use:** Prior 2026-09-29 / 2026-11 threat-model gaps (`THREAT_MODEL.md:69,107,110`) and earlier `code-review-2026-11` findings were re-evaluated against `ad980f5` source. `THREAT_MODEL.md:110` (compressed ancillary PNG metadata inflation) was confirmed and remediated (`SEC-02`); `THREAT_MODEL.md:69` and `:107` remain `needs_validation` (`SEC-27`, `SEC-25`) because physical multi-account volumes and dual Keychain fault injection lie outside single-user local test boundaries.
- **Out-of-Scope / Deferred Coverage:** Physical multi-account APFS/exFAT/SMB testing (`SEC-27`), live Sparkle 2.10.1 EdDSA binary verification (`SEC-24`, dormant while `SUPublicEDKey` is absent), live GitHub branch/tag/runner settings (`SEC-26`), macOS 26.0 host runtime, live TCC/VoiceOver/Spaces qualification, and non-implemented deferred FR-15 S3 / FR-16 automation paths.

## 2. Executive Security Posture Summary

Across 40 raw hunter leads on `ad980f5`, independent Phase 3 verification deduplicated and calibrated **27 canonical records (`SEC-01`..`SEC-27`)**:
- **17 `confirmed` vulnerabilities (3 High, 10 Medium, 4 Low)** — **17/17 remediated** in `ad980f5..162ec5b` with test-first regression suites.
- **5 `hardening` items (no severity)** — **5/5 remediated** in `ad980f5..162ec5b`.
- **5 `needs_validation` leads (no severity)** — retained with exact blockers and safe local/owner-observed resolution plans (`NEEDS-VALIDATION.md`).
- **0 `rejected` records** in final `findings.json` (3 baseline leads recalibrated to `hardening`; 1 proposed `FileSink` `st_birthtimespec` fix empirically refuted on APFS/HFS+ and replaced with mode + dual-emptiness checks).
- **Zero RED-01..04 pre-redaction pixel disclosures** were introduced across all 15 performance optimizations and 22 security/hardening fixes.
- **Cross-Model Adversarial Review (Rounds 1–4, `gpt-6.2-astra` + independent reviewer):** Caught and closed **5 P1 blockers**, **8 actionable P2 findings**, and **3 follow-up edge cases** (post-PUT screen-lock uncertainty reporting, no-editor confirmed upload link alerting, Return-key `"OK"` default, and ordinary Automatic Pin focus preservation). On `162ec5b`, **0 introduced P0/P1 findings remain**; `gpt-6.2-astra` honestly retains a **`BLOCK`** verdict on a **pre-existing `ad980f5` (v0.16.0) product gap** (ordinary Automatic Pin + GitHub auto-upload has no nonactivating surface to display the validated upload link, plus a narrow `Close All Pins` inference edge in `AppModel.swift:534`). That gap is transparently disclosed below for owner decision or explicit waiver before any production tag/release.

## 3. Confirmed Findings Table (All 17 Remediated in 0.16.1 Candidate)

| ID | Severity | Title | Affected Boundary | One-Line Observed Result (Baseline `ad980f5`) | Status in `162ec5b` |
|---|---|---|---|---|---|
| `SEC-01` | **High** | Unsealed side-effect preferences (`snapsToInterfaceElements`, `writesDiagnosticsFile`, non-auto `githubUpload`) | Same-user plist → `SettingsStore` / `Policies` | Untrusted same-user plist edits activated AX snapping, disk diagnostics, or forged GitHub destination with `loadIssue == nil` and got re-sealed. | **Remediated** (`b704d49`) |
| `SEC-02` | **High** | Unbounded PNG ancillary metadata decompression (`zTXt`/`iTXt`/`iCCP`) passed to ImageIO | Untrusted PNG file → `DecodePNGStructure` → ImageIO | 2,147-byte `zTXt` chunk inflated to 2,097,152 chars inside ImageIO; only `iDOT` was withheld (`THREAT_MODEL.md:110`). | **Remediated** (`f4a6aa4`) |
| `SEC-03` | **High** | GitHub Enterprise `internal` repository accepted by `private == true` check | GitHub API JSON → `GitHubUploader` | `Repository` checked only `private` (`true` for GHE `internal` repos), bypassing ADR-006 private-only boundary. | **Remediated** (`3fdfe90`) |
| `SEC-04` | **Medium** | `FileSink` staging directory substitution and ignored `unlinkat` cleanup errors | Shared folder peer → `FileSink.Stage` | `Stage.init` cleared ACL/mode without checking emptiness or `0700` mode; `Stage.remove` ignored `ENOTEMPTY`. | **Remediated** (`d0768a0`, `2f1efc2`) |
| `SEC-05` | **Medium** | `DragOutProvider` bypassed `FileSink` descriptor-pinned `O_NOFOLLOW` staging | Drag receiver URL → `DragOutProvider` | Receiver-supplied URL was written via raw `Data.write(to:)`, skipping `isFileURL`, `O_NOFOLLOW`, and private staging. | **Remediated** (`d0768a0`, `23fd42e`, `be96a52`) |
| `SEC-06` | **Medium** | Preview `NSImageView`s allowed responder-chain Copy bypassing `ShareSnapshot` | AppKit responder chain → `NSPasteboard` | `DragChipView`, `QuickActionsExpandedImage`, and `QuickActionsThumbnailView` kept `allowsCutCopyPaste == true`. | **Remediated** (`155aead`) |
| `SEC-07` | **Medium** | Incomplete screen-lock and system-sleep teardown of exports, OCR, and scrolling | macOS lock/sleep → `SystemEventMonitor` → `AppModel` | Lock observer used `.coalesce` and left pending auto-exports/OCR/QuickActions alive; sleep left scroll/OCR alive. | **Remediated** (`155aead`, `24c492a`, `6a28d1b`, `a1a3256`, `162ec5b`) |
| `SEC-08` | **Medium** | Unbounded MainActor AX walk without PID/permission check in `LiveAutoScroll` + uncapped AX children | Foreign app AX server → `LiveAutoScroll` / `AXElementNode` | Synchronous 6 s × 24-hop AX IPC on `@MainActor` lacked `isTrusted` and bound `ownerPID` checks; `children(limit:)` walked full list. | **Remediated** (`9be6922`, `5d696b1`) |
| `SEC-09` | **Medium** | JPEG JFIF APP0 thumbnail bytes and HEIC `auxC` property boxes passed export allowlists | Rendered export → `ExportContainerFilter` | JPEG APP0 accepted trailing thumbnail bytes after byte 14; HEIC allowlisted `auxC` auxiliary property boxes. | **Remediated** (`69353d8`) |
| `SEC-10` | **Medium** | Percent-encoded and non-ASCII hosts accepted and decoded in QR and `ExternalLinkPolicy` | Untrusted QR/URL → `QRPayloadClassifier` / `ExternalLinkPolicy` / Inspector | Hosts like `https://trusted.com%40evil.com` or `%D0%B0pple.com` passed validation and rendered decoded in UI. | **Remediated** (`b2b22f3`, `f1badaa`, `fc5a396`) |
| `SEC-11` | **Medium** | Single-shot freeze-expiry sleep and unbounded `drainingRead` wait in `CaptureCoordinator` | Monotonic timer / SCK read → `CaptureCoordinator` | Early sleep wakeup left frozen frame live past deadline; `commitSelection` awaited `drainingRead` indefinitely. | **Remediated** (`155aead`) |
| `SEC-12` | **Medium** | Missing auto-scroller stop on Pause, missing live preference/trust rechecks, and `settleElapsed` epoch gap | Scroll UI / Settings → `ScrollSessionModel` | `pause()` did not stop `autoScroller`; mid-scroll pref disable and pause/resume races lacked guards. | **Remediated** (`155aead`, `422ecc8`, `cba803a`) |
| `SEC-13` | **Medium** | Release script tag/ancestry/signature verification gaps and unlocked SwiftPM check/E2E commands | Release tag & build scripts → `release.sh` / `check.sh` / `e2e.sh` | Lightweight/off-main tags accepted, caller-tree binary scanner invoked, DMG signature unverified, SwiftPM locks omitted. | **Remediated** (`b771b6b`) |
| `SEC-14` | **Low** | Stealth seal tampering/stripping ignored when `grantsSideEffects == false` (or prefs blob deleted) | Same-user plist → `SettingsStore` / `KeychainPreferenceIntegrity` | Clearing `autoRedactsSensitiveText` or deleting prefs while a Keychain seal was active loaded silently with `loadIssue == nil`. | **Remediated** (`b704d49`, `3f9a939`) |
| `SEC-15` | **Low** | Unvalidated Sparkle `displayVersionString` rendered verbatim in native alert | Untrusted `appcast.xml` → `SparkleUpdateService` → `MessagePresenter` | Arbitrary multi-line/bidi strings from appcast XML flowed unvalidated into update alert copy (dormant until `SUPublicEDKey` ships). | **Remediated** (`fc5a396`) |
| `SEC-16` | **Low** | `ImportLimits.check(pixelSize:)` lacked `maxSide = 32_768` bound | Untrusted PNG/JPEG header → `ImportLimits` | 85-byte `40,000,000 × 1` PNG decoded up to 160 MiB before failing in render budget. | **Remediated** (`ab5ceb5`) |
| `SEC-17` | **Low** | In-flight OCR and QR recognition tasks not cancelled on clear/close/supersede | Editor lifecycle → `EditorModel+Recognition` | Clearing or closing editor invalidated request IDs but left background Vision tasks executing. | **Remediated** (`51aaacd`) |

Detailed reproduction traces, conditions, fixes, and regression test names for all 13 High/Medium confirmed findings are in [`FINDINGS-DETAIL.md`](FINDINGS-DETAIL.md), and all 22 machine-readable `confirmed` + `needs_validation` records are in [`findings.json`](findings.json).

## 4. Needs Validation Table (No Severity Assigned)

Full details and exact verification steps live in [`NEEDS-VALIDATION.md`](NEEDS-VALIDATION.md).

| ID | Title | Primary Trace | Exact Blocker | Next Step (Local / Owner-Observed) |
|---|---|---|---|---|
| `SEC-23` | Sandboxed `NSFilePromiseReceiver` out-of-container URL handling | `Packages/RecortiaKit/Sources/MacPlatform/DragOutProvider.swift:66` | macOS 26/27 AppKit/`pboard` sandbox confinement behavior is an OS-runtime property outside unit tests. | Local dummy sandboxed receiver app requesting a disposable scratch path outside its container. |
| `SEC-24` | Sparkle 2.10.1 binary XCFramework signature/redirect/WebView enforcement | `Packages/RecortiaKit/Sources/MacPlatform/SparkleUpdateService.swift:136` | `SUPublicEDKey` is intentionally omitted in 0.16.x; Sparkle binary behavior is dormant until key provisioning. | Loopback HTTPS appcast harness before shipping `SUPublicEDKey` testing unsigned/DSA enclosures, redirects, and release-note isolation. |
| `SEC-25` | Simultaneous `SecItemUpdate` + `SecItemDelete` failure replay window (`THREAT_MODEL.md:107`) | `Packages/RecortiaKit/Sources/MacPlatform/KeychainPreferenceIntegrity.swift:116` | Live macOS data-protection Keychain dual-failure cannot be forced without fault injection against system Securityd. | Dedicated platform Keychain fault-injection test verifying fail-closed behavior on persistent update+delete failure. |
| `SEC-26` | External GitHub repository/Pages/runner protection posture | `.github/workflows/ci.yml:1` | GitHub branch/tag protection rules, Pages source, and `xcode-27` runner isolation live outside repository source. | Owner inspection of `mneves75/recortia` rulesets (`protect-main`, tag protection), Pages settings, and self-hosted runner isolation. |
| `SEC-27` | Physical multi-account / non-APFS `FileSink` & live macOS 26/27 Space/TCC qualification (`THREAT_MODEL.md:69`) | `Packages/RecortiaKit/Sources/MacPlatform/FileSink.swift:699` | Requires two distinct macOS user accounts, mounted exFAT/SMB volumes, and live macOS 26.0/27.x desktop hardware. | Physical multi-account volume test and manual Space/TCC qualification run on hardware. |

## 5. Hardening Notes (5/5 Remediated) & Positive Source Patterns

### Hardening Items Remediated
- **`SEC-18`** (`MacPlatform/KeychainPreferenceIntegrity.swift`, `b704d49`): Log non-`errSecSuccess`/non-`errSecItemNotFound` `SecItemDelete` statuses in `DataProtectionSealStore.remove()`.
- **`SEC-19`** (`Imaging/RenderEngine.swift`, `Features/EditorCanvasRenderer.swift`, `9a0f785`, `c1d85ea`): Clip magnifier source composition to `content` rect identically in both export and editor preview (WYSIWYG parity; crop remains non-privacy per `THREAT_MODEL.md:134`).
- **`SEC-20`** (`Imaging/SensitiveText.swift`, `Imaging/TextLineRegions.swift`, `84b8ba3`): Guard `pixelsPerPoint.isFinite && pixelsPerPoint > 1` before tiling/line-region calculations.
- **`SEC-21`** (`Features/ExportCoordinator.swift`, `fc5a396`, `7211535`): Forward caller Swift `Task` cancellation to both `snapshotTask` and `uploadTask` via `withTaskCancellationHandler` so cancelling an export before PUT handoff yields 0 remote writes.
- **`SEC-22`** (`Imaging/ExportEncoder.swift`, `69353d8`): Cross-check HEIC `iinf` `entry_count == entries.count` and reject non-empty `infe` `item_name`.

### Positive Source Patterns Confirmed
- Single `ShareSnapshot` export gate enforced by `ShareSnapshotConstructionTests` and `ArchitectureBoundaryScanTests`.
- Pre-filter source-pixel opaque masking (`RED-01..05`) with planted negative controls and deterministic privacy epochs.
- Data-protection Keychain HMAC generation sealing over side-effect consent with strict fail-closed fallback.
- Descriptor-pinned `FileSink` (`openat`/`O_NOFOLLOW`/`fstat` identity verification) with private staging and atomic publish.
- Ephemeral, redirect-free, cookie-free `URLSession` in `GitHubUploader` with session-versioned consent identity.

## 6. Cross-Model Adversarial Review Rounds & Pre-Existing Tension

Independent cross-model verification (`gpt-6.2-astra`, high reasoning, read-only Codex sandbox) ran across 4 rounds (`codex-astra-review.md`, `codex-astra-recheck-23fd42e.md`, `codex-astra-recheck-be96a52.md`, `codex-astra-recheck-a1a3256.md`, `codex-astra-recheck-162ec5b.md` in `/Volumes/MARCUS_S7/ARCHIVE/dev-scratch/recortia/swarm-perf-2026-11/`):
- **Round 1 (`82adac4`):** Found 5 P1 blockers (`ExportCoordinator` `uploadTask` cancellation, `AppModel` pending auto-export after lock, `EditorCanvasBackingCache` `ObjectIdentifier` ABA poisoning, `RenderEffects.blur` 384 MiB budget bypass, `ScrollFrame.transposeRaw` `UInt32` UB) and 8 actionable P2s → all closed in `23fd42e`.
- **Round 2 (`23fd42e`):** Caught 1 P1 regression (`guard !Task.isCancelled` suppressing ADR-006 post-PUT `.completionUnknown`) + 2 incomplete P2s (`ScrollSessionModel` cancelled `settleTask` pause/resume race, late `DragChip` leftover error after dismissal) → all closed in `be96a52`.
- **Round 3 (`be96a52`):** Caught 1 narrow P1 (confirmed upload URL dropped after screen lock on no-editor thumbnail/pin path) → closed in `a1a3256` with `MessagePresenter.uploadedToGitHub` + `ExternalLinkPolicy.canOpen` double validation.
- **Round 4 (`a1a3256` → `162ec5b`):** Fixed Return-key default (`"OK"` first, `"Open Link"` second) and preserved Automatic Pin nonactivating foreground focus (`preservesForeground: true`).
- **Transparent Residual Disclosure (`162ec5b`):** **0 P0, 0 P1 regressions introduced in `ad980f5..162ec5b`.** `gpt-6.2-astra` retains `BLOCK` solely on the **pre-existing `ad980f5` (v0.16.0) ADR-006 vs ADR-007 product gap** (ordinary Automatic Pin carries no nonactivating URL display, plus a narrow inference edge if **Close All Pins** runs mid-render while an upload succeeds). Before any production release tag, the owner must either authorize a nonactivating pin link UI surface or record an explicit waiver for this pre-existing gap alongside `SEC-11`/`SEC-17`/`SEC-18` (prior waiver list) and physical runtime gates.

## 7. Coverage Summary (from `coverage-ledger.json`)

- **Total coverage units:** `23` (sorted canonically in [`coverage-ledger.json`](coverage-ledger.json))
- **Status breakdown:** `20 candidate` (covering all 17 `confirmed` + 5 `needs_validation` fingerprints across all attack surfaces), `3 covered` (positive-control verification of `ShareSnapshot`/RED-01..04 isolation, `DirectPNGEncoder` opaque container boundary, and `EditorCanvasBackingCache` RED-03 serial invalidation), `0 blocked`, `0 deferred`, `0 planned`.
- **Validators:** Both `validate-findings.cjs` and `validate-coverage-ledger.cjs` pass with exit 0.
