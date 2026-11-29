# Recortia Security Audit — Confirmed High & Medium Findings Detail (2026-11)

All 13 confirmed High and Medium findings below were verified against baseline `main` (`ad980f5`) and remediated with test-first regression coverage in the 0.16.1 candidate (`162ec5b`).

---

## SEC-01 — Unsealed Side-Effect Preferences (`snapsToInterfaceElements`, `writesDiagnosticsFile`, non-automatic `githubUpload`) [High]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/Features/SettingsStore.swift:110` (`SettingsStore.load`): reads `Preferences` JSON from user defaults writable by any unsandboxed same-user process.
  2. `propagation` — `Packages/RecortiaKit/Sources/Domain/Policies.swift:485` (`Preferences.grantsSideEffects`): previously returned `false` when only `snapsToInterfaceElements`, `writesDiagnosticsFile`, or non-automatic `githubUpload` was enabled.
  3. `sink` — `Packages/RecortiaKit/Sources/Features/SettingsStore.swift:131` (`SettingsStore.load`): accepted unsealed tampered preferences with `loadIssue == nil`, allowing a subsequent routine `update` to re-seal attacker-chosen values.
- **Principal & Resource:** Unprivileged same-user process lacking Screen Recording / Accessibility grants tampering with `dev.mvneves.Recortia` preferences plist to trigger AX snapping, persistent diagnostics file writes, or forged GitHub upload destination.
- **Native Bounded Reproduction:** Write unsealed JSON payloads containing individually `snapsToInterfaceElementsChoice: true`, `writesDiagnosticsFileChoice: true`, or `githubUpload: {destination: "attacker/repo", automatic: false}` into in-memory `PreferenceStorage` and instantiate `SettingsStore`.
- **Observed Output & Invariant:** On `ad980f5`, all three loaded with `loadIssue == nil` and retained tampered flags. After `b704d49`, all three yield `loadIssue == .unverifiedConsent` and drop the tampered fields via `withoutSideEffectConsent`.
- **Conditions & Containment:** Requires local same-user write access to user defaults (explicitly in scope per `THREAT_MODEL.md:30`).
- **Remediation & Regression:** Updated `Preferences.grantsSideEffects` and `withoutSideEffectConsent` (`b704d49`), updated Settings warning copy (EN + pt-BR), added tests in `SettingsIntegrityTests.swift`, updated `GitHubPreferencesTests.swift:23`.

---

## SEC-02 — Unbounded PNG Ancillary Metadata Decompression Passed to ImageIO [High]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/Imaging/DecodeImage.swift:18` (`ImageDecoder.decode`): accepts untrusted PNG data from file, pasteboard, or drop.
  2. `propagation` — `Packages/RecortiaKit/Sources/Imaging/DecodeContainerHeaders.swift:155` (`DecodePNGStructure.layout`): previously withheld only `iDOT`, forwarding compressed `zTXt`, `iTXt`, and unbounded `iCCP` chunks verbatim.
  3. `sink` — `Packages/RecortiaKit/Sources/Imaging/DecodeImage.swift:46` (`CGImageSourceCopyPropertiesAtIndex`): ImageIO inflated attacker-controlled compressed metadata chunks without a pre-decode decompression cap.
- **Principal & Resource:** Remote or local supplier of a crafted PNG opened/pasted/dropped into Recortia; Recortia process memory.
- **Native Bounded Reproduction:** Pass a synthetic 1×1 PNG carrying a 2,147-byte `zTXt` chunk decompressing to 2 MiB (or an `iCCP` chunk decompressing past 4 MiB) to `ImageDecoder.decode`.
- **Observed Output & Invariant:** On `ad980f5`, `zTXt` inflated to 2,097,152 characters inside ImageIO (`THREAT_MODEL.md:110`). After `f4a6aa4`, `zTXt`/`iTXt`/`tEXt` and non-allowlisted ancillary chunks are withheld prior to ImageIO, `iCCP` is streaming-inflated and capped at 4 MiB (`ImportError.corrupt` above budget), unknown critical chunks fail closed, and non-IDAT chunk count is capped at 1,024 while keeping `maxImageDataChunks == 65_536`.
- **Conditions & Containment:** Requires user-initiated open/paste/drop; total input bytes remain bounded at 64 MiB.
- **Remediation & Regression:** Strict chunk allowlist + 4 MiB streaming zlib `iCCP` check in `DecodeContainerHeaders.swift` (`f4a6aa4`); regression suite in `DecodeHardeningTests.swift`.

---

## SEC-03 — GitHub Enterprise `internal` Repository Accepted as Private [High]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/MacPlatform/GitHubUploader.swift:349` (`Repository` JSON decode): parsed only `private`, `archived`, and `full_name` from `GET /repos/{owner}/{repo}`.
  2. `sink` — `Packages/RecortiaKit/Sources/MacPlatform/GitHubUploader.swift:242` (`GitHubUploader.verifyRepository`): checked only `guard repository.private else { throw .publicRepository }`, admitting GitHub Enterprise `{"private": true, "visibility": "internal"}` repositories visible to an entire organization/enterprise.
- **Principal & Resource:** User configuring or uploading to a GitHub Enterprise repository whose visibility is `internal` (violating ADR-006 strict private-only contract).
- **Native Bounded Reproduction:** Feed mock HTTP response `{"private": true, "visibility": "internal", "archived": false, "full_name": "org/internal-repo"}` (and missing `visibility`) to `GitHubUploader.upload` in `GitHubUploadTests`.
- **Observed Output & Invariant:** On `ad980f5`, upload proceeded to `GET /contents` and `PUT`. After `3fdfe90`, `"visibility": "internal"` throws `.publicRepository` and absent `"visibility"` fails closed before any contents request or upload.
- **Conditions & Containment:** Requires user-configured opt-in GitHub upload targeting a GHE `internal` repository.
- **Remediation & Regression:** Added `visibility: String?` and enforced `repository.private && repository.visibility == "private"` (`3fdfe90`); regression tests in `GitHubUploadTests.swift`.

---

## SEC-04 — `FileSink` Stage-Directory Substitution & Ignored `unlinkat` Cleanup Error [Medium]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/MacPlatform/FileSink.swift:699` (`Stage.init`): created staging directory with `mkdirat` and reopened via `openat` in a shared writable folder.
  2. `sink` — `Packages/RecortiaKit/Sources/MacPlatform/FileSink.swift:718` (`clearACL`/`changeMode(0o700)`) and `:841` (`Stage.remove`): mutated ACL/mode without checking directory emptiness or `0700` mode, and ignored `unlinkat(..., AT_REMOVEDIR)` errors (`ENOTEMPTY`).
- **Principal & Resource:** Co-tenant or peer process in a shared destination folder swapping the staging name with an existing user-owned directory or injecting a foreign file under a `directory_inherit` ACL.
- **Native Bounded Reproduction:** Test hook swapping a non-empty user-owned directory, a `0755` empty directory, or injecting a foreign entry between `mkdirat` and `clearACL` in `FileSinkTests`.
- **Observed Output & Invariant:** On `ad980f5`, swapped directory's ACL/mode was cleared and `ENOTEMPTY` on removal returned `leftover == nil`. After `d0768a0` + `2f1efc2`, `Stage.init` checks `isEmpty` and `(st_mode & 0o0077) == 0` before `clearACL`/`changeMode`, re-checks `isEmpty` afterwards, and `Stage.remove` reports `leftover = folderName` on non-`ENOENT` `unlinkat` failure.
- **Conditions & Containment:** Requires attacker write access to the chosen save directory. Note: empirical testing refuted `st_birthtimespec` checks on APFS/HFS+, so mode + dual-emptiness checks are used instead.
- **Remediation & Regression:** Hardened `Stage.init` and `Stage.remove` (`d0768a0`, `2f1efc2`, `523d789`); tests in `FileSinkTests.swift` and `FileSinkVolumeTests.swift`.

---

## SEC-05 — `DragOutProvider` Bypassed `FileSink` Hardened Staging [Medium]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/MacPlatform/DragOutProvider.swift:58` (`filePromiseProvider(_:writePromiseTo:completionHandler:)`): receives destination `url` from drop receiver.
  2. `sink` — `Packages/RecortiaKit/Sources/MacPlatform/DragOutProvider.swift:66`: called `snapshot.bytes.write(to: url, options: [.withoutOverwriting])`, bypassing `FileSink`'s `isFileURL`, `O_NOFOLLOW`, inode-pinned parent folder, and `0700`/`0600` staging.
- **Principal & Resource:** Malicious or buggy drag-and-drop receiver supplying a non-file URL or symlink target path.
- **Native Bounded Reproduction:** Invoke `DragOutProvider` with an `https://` URL and with a destination symlink in `DragOutProviderTests`.
- **Observed Output & Invariant:** On `ad980f5`, `Data.write` skipped `FileSink` invariants and swallowed `SinkError.leftover`. After `d0768a0`, `23fd42e`, and `be96a52`, `DragOutProvider` routes writes through `FileSink().save(snapshot, to: url, overwrite: false)` and propagates `SinkError` (including late `.leftover(name:)` after `DragChipPanel` dismissal).
- **Conditions & Containment:** Requires user-initiated drag-out into a receiving application.
- **Remediation & Regression:** Routed through `FileSink().save` and preserved `SinkError` through `DragChip` (`d0768a0`, `23fd42e`, `be96a52`); tests in `DragOutProviderTests.swift`.

---

## SEC-06 — Preview `NSImageView`s Permitted Responder-Chain Copy [Medium]

- **Trace:**
  1. `entrypoint` — `RecortiaApp/App/DragChip.swift:130`, `RecortiaApp/Capture/QuickActionsPanel.swift:455`, and `:494`: constructed `NSImageView` previews with AppKit's default `allowsCutCopyPaste == true`.
  2. `sink` — AppKit responder chain `copy:` writes raw `NSImage` TIFF/representations directly to `NSPasteboard.general`, bypassing `ClipboardSink`, `ExportLease`, and `ShareSnapshot`.
- **Principal & Resource:** User or keyboard shortcut invoking `copy:` while a preview image view has responder focus.
- **Native Bounded Reproduction:** Inspect `allowsCutCopyPaste` on `DragChipView`, `QuickActionsExpandedImage`, and `QuickActionsThumbnailView` instances.
- **Observed Output & Invariant:** On `ad980f5`, `allowsCutCopyPaste` was `true` on all three views. After `155aead`, all three explicitly set `allowsCutCopyPaste = false`.
- **Conditions & Containment:** Limited to views already holding sanitized thumbnails/previews, but violated the single-gate `ShareSnapshot` pasteboard invariant.
- **Remediation & Regression:** Set `allowsCutCopyPaste = false` on all three views (`155aead`) with assertions in tests.

---

## SEC-07 — Incomplete Screen-Lock & Sleep Teardown of Exports, OCR, and Scrolling [Medium]

- **Trace:**
  1. `entrypoint` — `RecortiaApp/App/SystemEventMonitor.swift:23`: observed `com.apple.screenIsLocked` with default `.coalesce` suspension behavior (delayed while app is inactive).
  2. `propagation` — `RecortiaApp/App/AppModel.swift:430`: `.screenLocked` omitted `quickActions.cancelTextCopy()`, `quickActionsUI?.dismiss()`, `features.export.cancel()`, and tracked pending auto-export tasks; `.sleeping` omitted scroll and OCR cancellation.
  3. `sink` — `Packages/RecortiaKit/Sources/Features/EditorModel+Export.swift:45`: an export waiting on masking or an export slot could fire to clipboard/disk/GitHub after screen lock.
- **Principal & Resource:** Locked/sleeping workstation where sensitive captures or queued exports must not leak to clipboard, disk, or GitHub while unattended.
- **Native Bounded Reproduction:** Hold masking or export slot, deliver `.screenLocked` (or `.sleeping` during OCR/scroll), release masking, and inspect sink write counts (`EditorAutoRedactionTests`, `QuickActionsModelTests`, `Scenarios+AutomaticExport`).
- **Observed Output & Invariant:** On `ad980f5`, queued auto-exports still fired after lock and sleep left OCR/scroll active. After `155aead`, `24c492a`, `6a28d1b`, `a1a3256`, and `162ec5b`, lock uses `.deliverImmediately`, cancels tracked auto-export tasks (0 pre-handoff writes while preserving ADR-006 post-PUT `.completionUnknown` and confirmed link alerts with `"OK"` default), dismisses QuickActions, and sleep cancels OCR copy and active scroll collection (preserving `.reviewing`).
- **Conditions & Containment:** Requires screen lock or sleep occurring during an active capture/masking/scroll/OCR operation.
- **Remediation & Regression:** Hardened `SystemEventMonitor`, `AppModel`, `QuickActionsModel`, `ScrollSessionModel`, and `MessagePresenter` (`155aead`..`162ec5b`) with regression tests across unit and E2E suites.

---

## SEC-08 — Unbounded MainActor AX Walk Without PID/Trust Checks + Uncapped AX Children [Medium]

- **Trace:**
  1. `entrypoint` — `RecortiaApp/App/LiveScrolling.swift:172` (`LiveAutoScroll.isAtEnd`): called on `@MainActor` during automatic scrolling.
  2. `sink` — `RecortiaApp/App/LiveScrolling.swift:175` & `RecortiaApp/App/LiveInterfaceElements.swift:59`: walked up to 24 AX parent hops synchronously with default 6 s timeout (up to 144 s freeze) without verifying `AccessibilityPermission.isTrusted` or `AXUIElementGetPid(hit) == boundOwnerPID`; `AXElementNode.children(limit:)` iterated the full `list` before slicing.
- **Principal & Resource:** Unresponsive or foreign-PID window under the scroll point freezing Recortia's main thread or exposing unrelated app AX state.
- **Native Bounded Reproduction:** Invoke `isAtEnd` with untrusted Accessibility or mismatched PID, and invoke `AXElementNode.children(limit:)` with an oversized array.
- **Observed Output & Invariant:** On `ad980f5`, `isAtEnd` ran on `@MainActor` without PID/trust checks and `children(limit:)` processed unbounded entries. After `9be6922` + `5d696b1`, the AX walk runs `@concurrent` off `@MainActor` with 50 ms per-call AX messaging timeout, 250 ms total deadline, `isTrusted` guard, `ownerPID` check, and `.prefix(limit)`.
- **Conditions & Containment:** Requires opt-in automatic scrolling or element snapping with Accessibility enabled.
- **Remediation & Regression:** Bounded `@concurrent` AX helper + `.prefix(limit)` (`9be6922`, `5d696b1`) with tests.

---

## SEC-09 — JPEG JFIF APP0 Thumbnails & HEIC `auxC` Property Boxes Allowed in Export Filter [Medium]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/Imaging/ExportEncoder.swift:188` and `:331` (`ExportContainerFilter`).
  2. `sink` — `ExportContainerFilter.jpeg` accepted any APP0 segment starting with `"JFIF\0"` (allowing uncompressed RGB thumbnails after byte 14); `ExportContainerFilter.heic` allowlisted `auxC` (auxiliary depth/matte/alpha metadata boxes).
- **Principal & Resource:** Sanitized export container carrying unexpected thumbnail or auxiliary image metadata violating RED-02 container allowlist.
- **Native Bounded Reproduction:** Pass a JPEG APP0 segment with non-zero thumbnail dimensions/payload and an HEIC `ipco` box containing `auxC` to `ExportContainerFilter` (`ExportContainerTests`, `HEICItemGraphTests`).
- **Observed Output & Invariant:** On `ad980f5`, both passed the filter. After `69353d8`, JPEG APP0 must be exactly 14 bytes with `Xthumbnail == 0 && Ythumbnail == 0`, and HEIC rejects `auxC`.
- **Conditions & Containment:** Defense-in-depth over fresh ImageIO output; ensures encoder regressions cannot silently leak thumbnail/auxiliary data.
- **Remediation & Regression:** Tightened JPEG APP0 & removed `auxC` (`69353d8`); regression tests in `ExportContainerTests.swift` and `HEICItemGraphTests.swift`.

---

## SEC-10 — Percent-Encoded & Non-ASCII Hosts Accepted and Decoded in QR / `ExternalLinkPolicy` [Medium]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/Imaging/QRPayloadClassifier.swift:32` (`QRPayloadClassifier.webURL`): parses untrusted QR string from a screenshot.
  2. `propagation` — `RecortiaApp/Editor/EditorInspectorView.swift:1853`: displayed `url.host(percentEncoded: false)`, decoding `%40`, `%23`, and Cyrillic homoglyphs in `"Opens <host>"`.
  3. `sink` — `Packages/RecortiaKit/Sources/MacPlatform/SystemIntegration.swift:34` (`ExternalLinkPolicy.canOpen`): validated `host(percentEncoded: false)`, admitting percent-encoded and non-ASCII hosts.
- **Principal & Resource:** Attacker embedding a crafted QR code (e.g., `https://trusted.com%40evil.com` or `https://%D0%B0pple.com`) in a screenshot to spoof the displayed destination domain before user click.
- **Native Bounded Reproduction:** Pass `https://trusted.com%40evil.com`, `https://evil.com%23.trusted.com`, `https://%D0%B0pple.com`, and `https://ex%61mple.com` to `QRPayloadClassifier.classify` and `ExternalLinkPolicy.canOpen`.
- **Observed Output & Invariant:** On `ad980f5`, URLs classified as `.webURL` / returned `true` and rendered decoded hosts. After `b2b22f3`, `f1badaa`, and `fc5a396`, all three sites enforce ASCII-only non-`%` `host(percentEncoded: true)`, no user/password, and no control/whitespace scalars.
- **Conditions & Containment:** Opening still required explicit user click (OCR-02), but host spoofing undermined user review.
- **Remediation & Regression:** Enforced across `QRPayloadClassifier`, `ExternalLinkPolicy`, and `EditorInspectorView` (`b2b22f3`, `f1badaa`, `fc5a396`) with unit tests in `QRDecodingTests.swift` and `MacPlatformTests`.

---

## SEC-11 — Single-Shot Freeze Expiry & Unbounded `drainingRead` Wait in `CaptureCoordinator` [Medium]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/Features/CaptureCoordinator.swift:216` (`freezeExpiry`) and `:314` (`commitSelection`).
  2. `sink` — `freezeExpiry` slept once without looping until `clock.uptime() >= deadline`, leaving a frozen display raster alive indefinitely on early wakeup; `commitSelection` awaited `drainingRead?.value` with no timeout.
- **Principal & Resource:** Frozen region-selection frame holding raw display pixels beyond expiry or wedging capture commit indefinitely.
- **Native Bounded Reproduction:** Inject a fake clock returning early from the first `sleep` call and a non-completing `drainingRead` in `CaptureCoordinatorTests`.
- **Observed Output & Invariant:** On `ad980f5`, frozen frame failed to expire after early wakeup and `commitSelection` hung indefinitely. After `155aead`, `freezeExpiry` loops until `deadline` and `commitSelection` bounds `drainingRead` with a finite deadline.
- **Conditions & Containment:** Triggered during opt-in frozen selection (`F` key) or stalled ScreenCaptureKit read.
- **Remediation & Regression:** Looped monotonic expiry check + bounded `drainingRead` wait (`155aead`); tests in `CaptureCoordinatorTests.swift`.

---

## SEC-12 — Missing Auto-Scroll Stop on Pause, Live Preference/Trust Rechecks, and `settleElapsed` Epoch Guard [Medium]

- **Trace:**
  1. `entrypoint` — `Packages/RecortiaKit/Sources/Features/ScrollSessionModel.swift:213` (`pause`), `:427` (`collect`), `:444` (`autoStep`), `:471` (`settleElapsed`).
  2. `sink` — `pause()` never called `autoScroller?.stop()`; `autoStep()` did not recheck `automaticScrollingEnabled`; `collect()` and `settleElapsed()` queried `isAtEnd` without rechecking `automaticScrollingEnabled && accessibility.isTrusted` or guarding `collectPauseEpoch` across `await`.
- **Principal & Resource:** Active automatic scrolling session continuing to synthesize scroll events or prematurely ending collection after Pause, preference revocation, or Accessibility revocation.
- **Native Bounded Reproduction:** Pause mid-scroll, flip `automaticScrollingEnabled` to `false`, and pause/resume across `settleElapsed`/`autoStep` in `ScrollSessionModelTests`.
- **Observed Output & Invariant:** On `ad980f5`, `autoScroller` was not stopped on pause, disabled pref continued stepping, and pause/resume races stalled or finalized early. After `155aead`, `422ecc8`, and `cba803a`, every guard and epoch recovery is enforced and verified.
- **Conditions & Containment:** Requires user-initiated opt-in automatic scrolling.
- **Remediation & Regression:** Hardened `ScrollSessionModel` (`155aead`, `422ecc8`, `cba803a`) with regression tests in `ScrollSessionModelTests.swift` and `ScrollSessionModelEndingTests.swift`.

---

## SEC-13 — Release Script Integrity Gaps & Unlocked SwiftPM Resolution in Gate Scripts [Medium]

- **Trace:**
  1. `entrypoint` — `scripts/release.sh:71`, `:144`, `:194`; `scripts/check.sh:37`; `scripts/e2e.sh:83`.
  2. `sink` — `release.sh` accepted lightweight/off-main tags, executed caller-tree `scripts/check-release-binary.sh` instead of `$src/scripts/check-release-binary.sh`, omitted explicit `TeamIdentifier=Q96FUTC5G8` / `Authority=Developer ID Application:` checks on the exported app, and omitted `codesign --verify --strict --verbose=2 "$dmg"`; `check.sh` and `e2e.sh` lacked `--force-resolved-versions` / `-onlyUsePackageVersionsFromResolvedFile`.
- **Principal & Resource:** Supply-chain and release-integrity boundary (`REL-01`/`REL-02`).
- **Native Bounded Reproduction:** Run `scripts/test-release-contract.py` with lightweight tag, off-main commit, mismatched TeamIdentifier/Authority, and caller-vs-source binary scanner fixtures.
- **Observed Output & Invariant:** On `ad980f5`, all four release checks were absent and `check.sh`/`e2e.sh` permitted SwiftPM resolution drift. After `b771b6b`, all checks are enforced and verified by 17/17 tests in `scripts/test-release-contract.py`.
- **Conditions & Containment:** Affects release engineering and CI/local build reproducibility.
- **Remediation & Regression:** Hardened `scripts/release.sh`, `scripts/check.sh`, `scripts/e2e.sh`, and `scripts/test-release-contract.py` (`b771b6b`).
