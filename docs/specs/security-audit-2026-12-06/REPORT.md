# Recortia Security Audit Report (2026-12-06)

> **Partial Validation Disclosure (`run_status: "incomplete"`, `incomplete_reason: "validation_budget_exhausted"`):**
> This `standard`-profile run enforced a strict 20-agent budget (`20/20` spent: 4 reconnaissance + 5 Wave-1 hunters + 2 distinct clean coverage critics + 6 Phase 3 candidate verifiers + 3 Phase 5 final-record verifiers). All 10 seeded coverage units closed cleanly through both Post-Wave and Final-Clean critics (`stop: true`, 0 `missing_units`, 0 `reassign_ids`), and all 6 consolidated candidates completed Phase 3 independent validation. Three of the four surviving Phase 3 candidates completed Phase 5 independent final-record verification in lexicographic fingerprint order; the fourth (`macplatform.library.unpinned-dirfd-and-stage-toctou`, linked to unit `Packages%2FRecortiaKit%2FSources%2FMacPlatform%2FLibraryPDFExporter.swift%23export::...`) passed Phase 3 (`confirmed`, `medium`, reproduced ACL inheritance on APFS) but reached the strict 20-agent cap before Phase 5. Per audit policy, it is omitted from `findings.json`, retained as an unresolved candidate in `coverage-ledger.json`, and listed separately below rather than counted as a Phase-5-verified finding.

## 1. Run Metadata & Scope
- **Profile & Budget:** `standard` profile, strict budget `20` agents (`20` spent: 4 recon, 5 hunters, 2 critics, 6 Phase 3 verifiers, 3 Phase 5 verifiers).
- **Source Ref:** Commit `e2ee52c` on branch `feat/distinguished-overhaul-2026-12` (clean worktree; 48 files changed since base `4d5c43b`).
- **Scope:** `Packages/RecortiaKit/Sources`, `RecortiaApp`, `scripts`, `.github/workflows` (prioritizing all changed/new surfaces since `4d5c43b` plus prior-audit revalidation boundaries).
- **Execution Policy:** `sandboxed-source-and-local-only` (read-only source inspection + minimal isolated local Swift/APFS probes on dummy fixtures; zero live endpoints, credentials, or shared services touched).
- **Prior Runs Used:** `docs/specs/security-audit-2026-11/`, `docs/specs/security-audit-2026-11-30/` (SEC-28..34 remediated before `4d5c43b`), `docs/specs/security-audit-2026-12-01/` (SEC-35..42 remediated before `4d5c43b`). Zero prior confirmed records remained open at `4d5c43b`.

## 2. Security Posture Summary
The core imaging, redaction, direct PNG decode/encode (`H8`/`H10`/`H14`), Base64 upload (`H1`), `blurredCapture`, extended `SensitiveText` regexes, `BoundarySnap`, explicit Domain state machines (`CaptureFreeze`, `ClosedCaptureSlot`, `QuickActions`, `QuitAfterLastWindow`), CI workflow (`ci.yml`), and release/updater gates (`release.sh`, `SparkleUpdateService`) held all tested trust boundaries cleanly. All confirmed and unresolved defects concentrated in the newly added/opt-in **Local Library & PDF Export** subsystem (`LibraryStore`, `LibraryPDFExporter`, `AppModel.archiveToLibraryIfEnabled`).

## 3. Confirmed Findings (Phase 5 Verified)

| Severity | Fingerprint | Title | Affected Boundary | One-Line Observed Result |
| --- | --- | --- | --- | --- |
| **medium** | `macplatform.library-store.load-thumbnail-bypasses-image-decoder` | `LibraryStore.loadThumbnail` passes unvalidated files directly to ImageIO, bypassing `DecodeContainerHeaders` and `ImportLimits` | Local Library directory -> ImageIO codec parser (`ADR-015 §4`, `SEC-02`/`SEC-16`) | All 6 synthetic adversarial payloads (GIF-as-PNG, TIFF-as-PNG, 40001×1000 PNG, 2 MiB `zTXt`, 5 MiB `iCCP`, 1,025 `tEXt`) decoded into thumbnails via `CGImageSourceCreateThumbnailAtIndex` whereas `ImageDecoder.decode` rejects them. |
| **low** | `macplatform.library-pdf-exporter.quartz-pdf-metadata-leak` | `LibraryPDFExporter.renderPDF` emits Core Graphics PDF output containing Quartz-injected `/Info` metadata | Exported library PDF -> external recipients | `CGContext(consumer:mediaBox:nil)` wrote `/Producer = "macOS Version 27.3 (Build 26C5056a) Quartz PDFContext"`, `/CreationDate`, and `/ModDate` into `/Info`, contradicting Recortia's zero-metadata guarantee. |

### SEC-43 (`medium`): `LibraryStore.loadThumbnail` bypasses `DecodeContainerHeaders` and `ImportLimits`
- **Source:** `Packages/RecortiaKit/Sources/MacPlatform/LibraryStore.swift:29,103-111,192`; `RecortiaApp/Library/LibraryView.swift:238-239`.
- **Lower-trust principal:** Another local UID, synced folder source, or external app placing a crafted `.png`/`.jpg`/`.jpeg`/`.heic` file in the chosen library folder.
- **Observed result:** Local reproduction using `LibraryStore`'s exact `CGImageSourceCreateThumbnailAtIndex` options returned non-nil thumbnails for GIF/TIFF renamed `.png`, a 40001×1000 PNG, a 2 MiB `zTXt` PNG, a 5 MiB `iCCP` PNG, and a 1,025-`tEXt` PNG.
- **Smallest source fix:** Import `Imaging` in `LibraryStore.swift`, validate PNG/JPEG inputs via `DecodeFormat.sniff`, `DecodePNGStructure`/`DecodeJPEGStructure`, and `ImportLimits` (or decode through `ImageDecoder.decode` / validated `decodableBytes`), and reject unsupported/unvalidated containers fail-closed.

### SEC-44 (`low`): `LibraryPDFExporter.renderPDF` leaks Quartz `/Info` metadata
- **Source:** `Packages/RecortiaKit/Sources/MacPlatform/LibraryPDFExporter.swift:24,42,66,113`.
- **Lower-trust principal:** External recipient of an exported library PDF.
- **Observed result:** Local Quartz `CGContext(consumer:mediaBox:nil)` run produced `/Producer`, `/CreationDate`, and `/ModDate` in `CGPDFDocument.info` and raw trailer `/Info`.
- **Smallest source fix:** Scrub/clear the `/Info` dictionary (e.g., via `PDFKit.PDFDocument` `documentAttributes = [:]` or direct `/Info` stripping) before returning PDF bytes, and assert zero `/Producer`/`/CreationDate`/`/ModDate` keys in `LibraryPDFExporterTests`.

## 4. NEEDS VALIDATION (Phase 5 Verified)

| Title | Repository Trace | Exact Blocker | Bounded Local Next Step | Owner-Observed Deployment Check |
| --- | --- | --- | --- | --- |
| Untracked library archive Task in `AppModel` writes captured screenshots to disk after screen lock, sleep, or editor close (`app.app-model.archive-to-library-untracked-task`) | `RecortiaApp/App/AppModel.swift:576 -> 669 -> 233 -> 245 -> 248` | `archiveToLibraryIfEnabled` is private inside `RecortiaApp` and no existing E2E scenario enables `keepsLocalLibrary` with `SystemEventMonitor` wired without editing the target. | Add a synthetic E2E/unit harness (with `SystemEventMonitor` wired) holding `makeSanitizedSnapshot`, triggering `.screenLocked`/`.sleeping`/`editor.close()`/`SecureMask`, and asserting zero PNG files written. | Enable opt-in Local Library (auto-redaction off), trigger capture, immediately lock screen (`Ctrl-Cmd-Q`) or close editor, confirm no file written. |

## 5. Unresolved Candidate Pending Phase 5 (Strict 20-Agent Budget Cap)
- **`macplatform.library.unpinned-dirfd-and-stage-toctou`** (linked unit: `Packages%2FRecortiaKit%2FSources%2FMacPlatform%2FLibraryPDFExporter.swift%23export::...`): Passed Phase 3 independent validation (`confirmed`, `medium`, high confidence — reproduced APFS inheritable ACL read leak `"0: group:everyone inherited allow read"` on `.recortia-pdf-*.tmp` and overwritten `0600` destination when using `open(0o600)` + `rename` instead of `POSIXFileSystem.save`, plus closed `O_NOFOLLOW` dirfds in `LibraryStore.validatedDirectory` and `LibraryPDFExporter.isRealDirectory`). Omitted from `findings.json` strictly because the 20-agent cap was reached before Phase 5; tracked for immediate remediation alongside SEC-43/SEC-44 and `AppModel.archiveToLibraryIfEnabled`.

## 6. Hardening Notes & Positive Source Patterns
- **Hardening notes (retained from ledger bookkeeping):**
  1. `ExportEncoder.swift:795-813`: `DirectPNGEncoder.encodeRGB24` performs `SIMD32`/`SIMD16` `storeBytes` at unaligned `dRow + 1`; replace with `withUnsafeBytes` + `memcpy`.
  2. `PinPanels.swift:125-133`: `clickThroughHoverTask` exits on `!isVisible` (capture suspend) without setting `clickThroughHoverTask = nil` or resetting `alphaValue = 1`.
  3. `SensitiveText.swift:558`: `.paymentCard` trailing lookahead `(?![\d.,\-])` misses card numbers followed by sentence punctuation; use `SensitiveTextMatcher.rightEdge`.
  4. `LibraryPDFExporter.swift:26-66`: Add `autoreleasepool`, cumulative pixel/output byte cap, `.isFileURL` validation, and `omittingEmptySubsequences: false` path splitting.
  5. `LibraryStore.swift:98-102`: Read `maxThumbnailFileBytes + 1` to reject growing files rather than silently truncating.
  6. `scripts/verify-tla.py:253-254`: Validate spec names against `^[A-Za-z0-9_-]+$`, pass `--force-resolved-versions` in `generate_swift_traces`, and scan all JSONL events in `parse_everystate_conform_result`.
  7. `Track4CleanRoomImagingTests.swift:39`: Split synthetic JWT fixture literal so `gitleaks` reports 0 hits.
  8. `Package.swift:23`: Sparkle `2.10.1` (`GHSA-gcjm-h3jh-p2vc`, dormant while `SUPublicEDKey` is omitted) — upgrade before provisioning `SUPublicEDKey`.
- **Positive source patterns:** `DecodePNGDirect` H8 memory ownership/unfilter bounds; `GitHubUploader` H1 single-buffer Base64 bounds; `RenderEngine` H10/H14 + `blurredCapture` `RED-01` isolation; `SensitiveTextMatcher` bounded ReDoS-free regexes; all 4 new Domain state machines (`CaptureFreeze`, `ClosedCaptureSlot`, `QuickActions`, `QuitAfterLastWindow`); `ci.yml` least-privilege `contents: read` + SHA pinning + `xcodegen.sh` byte-for-byte re-verification.

## 7. Coverage Summary
- **Total units:** `10` (`6 covered`, `4 candidate`, `0 blocked`, `0 deferred`).
- **Rejected Phase 3 candidates (not findings):** `ci/github-actions-runner-and-control-plane-isolation`, `macplatform.library-pdf-exporter.unbounded-multipage-memory`.
- **Coverage critics:** Post-Wave Critic 1 (`stop: true`, 0 gaps) and distinct Final-Clean Critic 2 (`stop: true`, 0 gaps).
