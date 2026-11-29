# Threat model — Recortia v1

**Status:** Security contract for the 0.x line (updated for the 0.16.1 source candidate following the 2026-11 six-phase security audit in [docs/specs/security-audit-2026-11/REPORT.md](docs/specs/security-audit-2026-11/REPORT.md)). Source review
and synthetic regressions cover the boundaries below; live capture and platform qualification
remain separate checks. Release and installation evidence and its limits are recorded in
BACKLOG.json.
**Owner:** Repository maintainer.
**Distribution assumption:** A direct-distribution, Hardened Runtime-enabled app that is not protected by App Sandbox. The tradeoff is recorded in ADR-0002.

## Assets and trust boundaries

Image import uses one shared read/decode admission slot across documents and layers.
Rejected requests do not materialize file/clipboard/drop-provider data. An admitted operation
keeps the slot through cancellation until its reader/decoder exits, then releases a discarded
asset. This limits overlapping workload; it does not establish a bound on framework RSS or
the allocation a single pasteboard provider performs before the byte budget can be checked.

Optional GitHub upload (authorized 2026-10-01) adds a repository-scoped token and sanitized
remote copies. ADR-006 owns its boundary: sealed opt-in, strict private destination verification
(`private == true && visibility == "private"`, rejecting GitHub Enterprise `internal` repos),
device-only app-scoped Keychain, bounded HTTPS without redirects, revision/consent checks,
caller-task cancellation forwarded to `uploadTask`, post-PUT uncertainty/confirmed-link reporting
across screen lock and closed editors (with `"OK"` as Return default and `ExternalLinkPolicy.canOpen`
double validation), and no automatic retry after an uncertain PUT. Git history and later repository
visibility or collaborator changes are outside local revocation guarantees.

Sensitive assets are screenshot pixels, recognized text, QR payloads, user clipboard content, chosen file destinations, future upload credentials, and release-signing/update keys. Settings are lower sensitivity but may still disclose user preferences or folder access. The clipboard, receiving applications, exported files, backups, OS services, and update infrastructure are separate trust domains.

Raw pixels may exist in bounded process memory for an explicit capture/edit session. Only the export pipeline may produce a ShareSnapshot; only an explicit user action may send that snapshot to a file, clipboard, drag receiver, or approved future uploader. The default application deliberately persists no capture/OCR archive. OS memory management and external applications are outside that control.

The model covers malicious imported inputs, malicious screenshot/QR text, accidental privacy leaks, compromised dependencies/update paths, and erroneous coding-agent changes. It does not promise confidentiality against a compromised operating system, a malicious process with equivalent privileges, physical observation, or a recipient who already has an earlier unredacted export.

A same-user process that lacks Recortia's Screen Recording or Accessibility grant is *not* treated as equivalent: it must not use Recortia as a confused deputy. Because a non-sandboxed app's preferences domain is writable by such a process, side-effect consent (automatic copy/save, the save folder, automatic scrolling, interface-element snapping, persistent local diagnostics file, and any configured GitHub destination) is honored only when the stored blob carries an HMAC seal over a generation counter, keyed by a secret in the data-protection keychain under Recortia's provisioned keychain access group, which other processes cannot create, read, replace, or roll back. An unsealed, mismatched, or older-generation blob loads with that consent off, and Settings says so. When a stored seal exists or the Keychain holds an active seal generation (`hasActiveSeal`), tampering, stripping the seal, or deleting the preferences blob also surfaces `.unverifiedConsent` so stealth downgrades (such as clearing automatic redaction) cannot re-seal silently. If Recortia cannot store a new generation, it attempts to delete the secret to invalidate older seals and logs unexpected Keychain delete errors. Persistent update-and-delete failure remains a platform validation gap (`SEC-25`) described below.

Secure masks cover source pixels twice: the regions bound when the mask is drawn (they follow the content if a layer moves), and, at render time, whatever layer lies under the mask's output rectangle now (a layer added or moved there later), always before any resample or effect. Secure masks are also the topmost output layer, over annotations and callouts. Any layer change while a mask exists advances the privacy epoch, so derived text, QR results, and pins go stale. Automatic export checks freshness against the live editor session. Capture requires Recortia to be excluded as an application and fails otherwise. Drag-out offers follow ADR-004: revocable until the receiver writes the file, never reported canceled once it has. Pins copy and drag out through the same coordinator and pipeline (ADR-007): only a pin rendered from a document exports, its raster is redrawn so nothing under transparent pixels survives, and closing it or a redaction that invalidates it revokes a pending offer.

## Threat register

Pending GitHub uploads bind the session's original consent identity before asynchronous work.
Changing GitHub configuration or resetting settings changes that identity. Restoring identical
preferences never revives the old intent; the final pre-write check rejects it (NET-01).

| Threat | Failure path | Required mitigation | Evidence |
|---|---|---|---|
| Insecure redaction | Source survives under blur, transparency, layers, metadata, or an alternate clipboard type | Opaque source replacement; pre-filter masking; new flattened encoding; metadata/type allowlists | RED-01/02/03 |
| Stale derivative leak | Old OCR, magnifier, pin, or delayed export contains masked pixels | Revision + privacy epoch; invalidate dependent caches; check completion identity | RED-03, PERM-02 |
| Wrong-source capture | Display/focus/target changes during selection or scrolling | Stable source token, shared geometry mapping, lifecycle cancellation, app-window exclusion | CAP-01, GEO-01, SCR-03 |
| Resource exhaustion | Huge image, overflow, excessive scroll frames, unbounded undo/cache | Predecode checks, checked arithmetic, explicit area/frame/time budgets, bounded queues | IO-01, SCR-04, PERF-01 |
| Accidental external action | Escape autosaves, QR opens itself, clipboard copied before privacy edits | Side effects only after user action; defaults off; QR review; commit-aware cancellation | OCR-02, EXP-02, RED-04 |
| Forged consent | Another process rewrites preferences to turn on auto-export to a folder it reads | HMAC seal over a generation, secret in the data-protection keychain; unsealed or replayed consent dropped; bookmarks resolved without mounting | SettingsIntegrityTests, PreferenceSealTests |
| Malicious data as instructions | Screenshot/issue text persuades an agent or future LLM to run commands | Data has no tool authority; strict action allowlists; human side-effect approval | AGENTS.md review; future AUTO/AI suite |
| Unwanted recording/control | Idle stream, hidden screen archive, global event tap, broad permissions | Capture only during explicit session; no Input Monitoring; no broad keylogging; separate auto-scroll consent | CAP-02, PERM-01/02, PRIV-01 |
| Disclosure through diagnostics | Image/OCR/path/QR appears in logs, CI artifacts, crash uploads | Content-free logs; synthetic fixtures; previewable diagnostics; no automatic upload | PRIV-01 |
| File corruption or escape | Implicit overwrite, malicious filename/path, partial save | User-selected destination; safe names; atomic save; no arbitrary path execution | EXP-02, IO-01 |
| Dependency or release compromise | Mutable action/package, fork secrets, malicious update | Locked reviewed inputs; protected release path; signature verification; least privilege | REL-01/02 |
| False security assurance | App claims universal secret detection, erasure, or compatibility | Scope-specific language; explicit unsupported cases; published validation status | RED-04; release review |

File saving binds the selected folder to a descriptor and performs saves and cleanup relative to
that descriptor (EXP-02). On volumes with enforced ownership, permissions and exclusive rename,
sanitized bytes first go into a private owner-only staging folder (`0700`) verified empty and
owner-only before clearing inherited ACLs and re-verified empty afterwards; `Stage.remove()`
reports any non-`ENOENT` directory-removal error as a leftover. `DragOutProvider` routes all
file-promise writes through `FileSink().save(..., overwrite: false)` and preserves `SinkError`
(including late `.leftover(name:)` after drag-chip dismissal). Replacement reads
the destination's ACL, group and mode through one checked descriptor. Final access is applied to
the staging file before it is published. Replace authorizes the entry at the destination name at
save time. A concurrent substitution can still cause failure and rollback.

On volumes without enforced ownership, such as FAT and exFAT, the guarantee is integrity. Other
accounts with access to that volume can read or change its contents. A new save claims its name
exclusively and verifies the bytes by reading them back. Cleanup removes only entries verified as
created by that save. Recortia reports any leftover it cannot remove safely.

The earlier NV-02 and NV-05 findings described the pathname-based implementation. Private staging
and descriptor-bound access are the corresponding mitigations in the current implementation.
Physical cross-account verification remains open. [Historical findings](docs/specs/code-review-2026-11/findings.md) · [Current implementation](Packages/RecortiaKit/Sources/MacPlatform/FileSink.swift)

## Non-sandboxed build review

This design avoids privileged helpers and assumes the app runs as the logged-in user. Hardened Runtime and TCC do not provide a general filesystem/network sandbox. Mitigations inside the application reduce accidental exposure but cannot prevent all behavior of compromised app code.

ADR-002 must record why a single non-sandboxed target was selected, whether a sandboxed core build was evaluated, which specific automatic-scrolling capabilities are incompatible with the chosen sandbox profile, and whether removing/deferring automatic scrolling would justify enabling App Sandbox instead. The agent must not claim that the tradeoff was tested before M0 evidence exists. A maintainer may select the safer reduced-scope profile through an explicit ADR update.

## Permission policy

Screen Recording is requested only for a user-initiated screen workflow. Accessibility is requested only for optional automatic scrolling and optional snapping to interface elements, which reads element frames only and never their text (ADR-010), and never on first launch. Manual scrolling, basic capture, and imported-image workflows stay independent of that grant. No Full Disk Access, Input Monitoring, Apple Events automation, microphone, camera, contacts, location, or notification permission is required for the core.

Permission denial/revocation is a supported state. Never change operating-system permission stores, auto-run reset commands, retry intrusive prompts endlessly, or advise disabling system protections. A dedicated test user may manually approve/revoke permissions while collecting release evidence.

## Redaction verification standard

RED-01 is the primary information-dependence check: changing pixels entirely inside a securely masked source region must not change the decoded sanitized export, including derivative samples and resampled edges. It is stronger than merely showing that OCR failed to read a word. RED-02 checks the container and alternate-representation boundary.

This is not a theorem that every possible application implementation is secure. Extend the tests whenever a new effect, image importer, encoding format, pasteboard type, document format, or external sink is added. All such changes require security review. Keep source retention in memory, independently reimported duplicates, and earlier external copies distinct from export-artifact confidentiality.

## Release and incident procedure

Signing/update key material must never be available to untrusted PR jobs, coding-agent prompts, or test fixtures. A named maintainer owns credential rotation, release approval, security reports, and removal of compromised published artifacts. Do not claim a public security-contact address exists until the maintainer sets it.

SECURITY.md's "Lost release device or exposed credential" runbook covers stopping distribution,
credential containment, artifact review, a corrected signed build and user notification without
assuming automatic updates. Key recovery and updater trust continuity still require a separately
authorized recovery exercise; writing the procedure does not qualify that exercise. For privacy
defects, describe which exports may have been affected rather than promising retroactive deletion
from recipients.

## 2026-11 security audit updates (0.16.1 candidate)

The six-phase security audit ([docs/specs/security-audit-2026-11/REPORT.md](docs/specs/security-audit-2026-11/REPORT.md)) closed 17 confirmed findings (`SEC-01`..`SEC-17`) and 5 hardening items (`SEC-18`..`SEC-22`), including:

- **Closed `THREAT_MODEL.md:110` (`SEC-02`):** `DecodePNGStructure.layout` now enforces an explicit PNG chunk allowlist (`IHDR`, `PLTE`, `tRNS`, `IDAT`, `IEND`, `sRGB`, `gAMA`, `cHRM`, `cICP`, `mDCV`, `cLLI`, `sBIT`, `eXIf`, `iCCP`), streaming-inflates and bounds `iCCP` at 4 MiB, fails closed on unknown critical chunks, withholds non-allowlisted ancillary chunks (`zTXt`, `iTXt`, `tEXt`, `iDOT`, etc.), and caps non-IDAT chunks at 1,024 while retaining `maxImageDataChunks == 65_536`. `ImportLimits.maxSide = 32_768` (`SEC-16`) closes extreme-aspect-ratio decode amplification.
- **Export & preview gates (`SEC-06`, `SEC-09`, `SEC-22`):** Preview `NSImageView`s disable `allowsCutCopyPaste`; JPEG exports require exact 14-byte thumbnail-free JFIF APP0; HEIC exports reject `auxC`, verify `iinf` counts, and reject non-empty `infe` `item_name`.
- **Lifecycle, AX, URLs, updater & release scripts (`SEC-07`, `SEC-08`, `SEC-10`, `SEC-11`, `SEC-12`, `SEC-13`, `SEC-15`, `SEC-17`):** `com.apple.screenIsLocked` uses `.deliverImmediately` and cancels pending automatic exports, OCR, and Quick Actions; sleep cancels active scrolling and OCR; `LiveAutoScroll.isAtEnd` runs `@concurrent` with 50 ms AX timeout, 250 ms deadline, `isTrusted`, and bound `ownerPID` checks; `QRPayloadClassifier`, `ExternalLinkPolicy`, and inspector enforce ASCII-only non-`%` hosts; `CaptureCoordinator` loops monotonic freeze expiry and bounds `drainingRead`; `ScrollSessionModel` stops `autoScroller` on pause and checks consent/epoch live; `SparkleEngine` validates `displayVersionString` strictly; `release.sh`/`check.sh`/`e2e.sh` enforce annotated `origin/main` tags, checked-out binary scanning, `TeamIdentifier`/`Authority`, DMG signature verification, and locked SwiftPM resolutions.

### Open validation leads & transparent residuals (`0.16.1` candidate)

- **Five `needs_validation` leads (`docs/specs/security-audit-2026-11/NEEDS-VALIDATION.md`):** `SEC-23` (sandboxed `NSFilePromiseReceiver` OS container enforcement), `SEC-24` (live Sparkle 2.10.1 binary XCFramework enforcement before `SUPublicEDKey` ships), `SEC-25` (dual Keychain `SecItemUpdate`+`SecItemDelete` failure, formerly line 107 below), `SEC-26` (external GitHub repo/Pages/runner protection), `SEC-27` (physical multi-account/exFAT/SMB `FileSink` and macOS 26/27 Space/TCC).
- **Accepted POSIX stage residual (`FileSink.swift:704-714`):** A theoretical same-user TOCTOU swap of an empty same-owner `0700` directory between `mkdirat` and `openat` in a writable parent folder remains accepted on POSIX filesystems.
- **Pre-existing Automatic Pin + GitHub upload link tension (from `ad980f5` / v0.16.0):** Ordinary uncancelled Automatic Pin preserves foreground focus (ADR-007) and raises no modal alert, leaving pin windows without a nonactivating surface to show the validated GitHub URL (ADR-006), plus a narrow edge if **Close All Pins** runs mid-render while an upload succeeds. Requires either owner-approved nonactivating pin link UI or explicit waiver before production release.

## Accepted residuals (0.10.0 beta)

### Additional validation gaps from the 2026-09-29 source review

These hypotheses have not been reproduced and are not confirmed vulnerabilities. Production
qualification retains their uncertainty rather than treating source review as proof:

- Keychain update and deletion can both fail. The deletion fallback described above guarantees
  revocation only when deletion succeeds; persistent failure and restart/replay need an injected
  platform test (tracked as `SEC-25`).
- ~~PNG IDAT expansion has an explicit budget; compressed ancillary metadata also needs adversarial
  fixtures to establish ImageIO's allocation behavior.~~ *(Confirmed and closed in 0.16.1 as `SEC-02`.)*
- Window identity can change between enumeration and capture. A dedicated desktop test must
  establish the behavior if the OS reuses a window ID across owners.

Confirmed corrections in beta3: macOS sharing Stop tears down scrolling and its timers; floating
foreign windows count as target occluders; Release validates the actual Keychain entitlement;
pixel-tool coordinates and loupe bounds use checked integer arithmetic. Synthetic evidence is
recorded in BACKLOG.json and does not substitute for the platform tests above.

### Previously accepted residuals

From the 2026-09-26 audit and independent reviews; each is either availability-only, requires the
user's own action, or needs a platform capability not yet adopted.

| Residual | Why it is accepted now | Path to close |
|---|---|---|
| Debug builds have no keychain access group, so automatic export consent lasts only for the session | Fails closed; Release builds are provisioned | None needed |
| Any process can post `com.apple.screenIsLocked` and cancel a capture or scroll | Fail-safe: it only cancels | Confirm with `CGSessionCopyCurrentDictionary` |
| Scrolling's source-window/focus binding has only synthetic verification | Identity is checked while collecting; each automatic event also checks owner, bounds, and the window under its point | Validate window switching and Recortia focus on a dedicated live-capture desktop |
| Chooser and overlay commits do not carry their request ID | A replaced session's UI can only commit into a session the user started | Bind commits to the active request ID |
| Auto-copy/auto-save cannot start while another export or drag is pending | Fails closed; automatic batches now report a busy failure | Retain the busy/cancellation regression |
| Paste and drop read the pasteboard item on the main thread before the 64 MiB check | Explicit user action; own-process availability only | Read off the main actor where AppKit allows |
| A TIFF-only clipboard is read and then refused as unsupported | By design: the bounded importer decodes only PNG and JPEG (FR-03); reading it lets the message say why | Add a bounded TIFF path only with its own validation and review |
| Magnifier callouts can show pixels outside a crop | Visible in the preview; crop is not a privacy control (FR-04) | Clip magnifier sources to the content rect |
| Stored `launchAtLogin`/`updateChecksEnabled` are unused | Never read; the system login-item status is authoritative | Remove the fields |
| Screen Recording loss during region or window selection is found only when the capture call fails | TCC still blocks the capture; the failure is reported | Re-check permission at commit |
| One shared export operation: a pending drag chip (until the receiver writes the file), from an editor or a pin, makes other exports return busy, and the chip does not name its source | Fails closed | Scope busy state per document; title the chip with the document |
| Each automatic-scroll step checks focus and target, not session or lock state | Lock and session-resign notifications stop the session | Check `CGSessionCopyCurrentDictionary` per step |
| A hand-edited `defaultExportScale` may use the whole 0.1…8 range, beyond the UI's 0.5/1/2 | Render and export budgets still bound the cost | Snap to the offered scales |
| Global shortcut assignments (KeyboardShortcuts' preferences and `RecortiaShortcutDefaultsOffered`) sit outside the preferences seal, so another same-user process can assign or revive a capture shortcut | A shortcut only starts a selection or opens the editor; exports still need the user or sealed consent, and Settings shows every assignment (ADR-005) | Drop stored shortcuts without ⌘, ⌃, or ⌥ at launch, or seal the assignments |
| Another app's ordinary hot key on the same keys is not detected, so both apps may react | Carbon reports only exclusive registrations; onboarding and Settings tell users to clear a default another app uses (ADR-005) | None available through public API |
| Scrolling-capture assembly makes transient full copies of the stitched image | Own-process memory, not attacker-amplified | Assemble directly into the final buffer |
| Reopening from the Dock before the menu was ever opened shows nothing | Functional only | Open Settings without the menu's hook |
