# Security Audit Report — 28-Vector Adversarial Assessment (`v0.24.0`, 2026-12-10)

Scope: `recortia` (`RecortiaKit` + `RecortiaApp` native macOS 26+ utility). Recortia is a local single-user macOS application with zero backend servers, multi-tenant APIs, payment processing, or SQL/NoSQL stores (`AGENTS.md`); items scoped exclusively to multi-tenant cloud services are marked **N/A (out-of-scope architecture)**, while every applicable desktop, URL/SSRF, filesystem/path, token/keychain, log, parser/container/decoder, and update-channel surface was audited and hardened.

## Summary of New Hardening Changes (2026-12-10)
1. **URL backslash authority confusion (`SEC-45` / Item #21):** `ExternalLinkPolicy.canOpen(_:)` (`Packages/RecortiaKit/Sources/Domain/Policies.swift`) now rejects any URL whose `absoluteString` contains `\`, closing WHATWG authority/path backslash ambiguity before browser handoff or Sparkle feed validation.
2. **Sparkle update feed policy unification (`SEC-46` / Item #27):** `SparkleUpdateService.feed(_:)` (`Packages/RecortiaKit/Sources/MacPlatform/SparkleUpdateService.swift`) now delegates host/userinfo/whitespace/control/backslash validation to `ExternalLinkPolicy.canOpen(_:)` alongside `scheme?.lowercased() == "https"` and `SUPublicEDKey`.
3. **HEIC ISO-BMFF structural & graph hardening (`SEC-47` / Item #23):** `ExportContainerFilter` (`Packages/RecortiaKit/Sources/Imaging/ExportEncoder.swift`) enforces `maxISOBoxes = 4_096` inside `isoBoxes(_:in:)`, uses overflow-safe `multipliedReportingOverflow`/`addingReportingOverflow` for `dimg` bounds, and rejects `tile == primary` self-references and duplicate tile IDs inside `checkPicture(_:)`.
4. **Adversarial parser & library regression coverage:** `DecodeHardeningTests`, `HEICItemGraphTests`, `LibraryStoreTests`, and `HistoricalBugPropertyTests` test spoofed HEIF, AVIF, SVG/XXE, AVI, MP4, backslash URLs, `dimg` self/duplicate tiles, and >4,096 ISO box payloads fail-closed.

## Full 28-Vector Matrix

| # | Vector | Applicability | Control & Verification Evidence |
| --- | --- | --- | --- |
| 1 | Route enumeration (admin/docs/config/metrics) | N/A | Local desktop binary; no HTTP server, admin route, or telemetry listener. |
| 2 | Route/path tricks (`;.json`, casing, `../` prefixes) | **Applicable (Filesystem)** | `LibraryStore` validates relative paths via pinned `O_DIRECTORY \| O_NOFOLLOW \| O_CLOEXEC` `openat` (`SEC-43`), rejects `.` / `..` / NUL / symlinks / dotfiles (`LibraryStoreTests.symlinkAndTraversalDefense`). `ExportCoordinator.named` strips only fixed image extensions. |
| 3 | OAuth client/API key probing | **Partial (Client upload)** | User supplies own fine-grained GitHub PAT held in macOS Keychain (`KeychainTokenStore`, strict ACL, zero plaintext logs); `SettingsStore` binds repo destination via fresh `githubUploadConsentID` (`SEC-01`, `SEC-03`). |
| 4 | Bulk scraping of public content | N/A | Local single-user tool; no public content API. |
| 5 | Forged tokens flooding logs/disk | **Applicable (Logs)** | `DiagnosticsLog` is opt-in (off by default), sealed under `Preferences.grantsSideEffects`, records typed enum events only (never tokens, URLs, paths, or error strings), and deletes cleanly on disable (`DiagnosticsLogTests`). |
| 6 | Invalid token brute-force | **Applicable (Settings/Upload)** | GitHub PAT stays solely inside caller Keychain; `GitHubUploader` verifies repo `private && visibility == "private"` before upload and fails closed on auth/permission error (`GitHubUploaderTests`). |
| 7 | NoSQL injection on device login | N/A | No NoSQL/SQL DB or device auth backend. |
| 8 | Forged Sign-in-with-Apple tokens | N/A | No remote authentication session or Apple ID token verifier. |
| 9 | Email OTP guessing | N/A | No email login or OTP verification. |
| 10 | Webhook token guessing | N/A | No incoming webhook listener or HMAC webhook endpoint. |
| 11 | Injection in URL identifiers | **Applicable (Outbound URLs / QR)** | `ExternalLinkPolicy.canOpen` restricts QR/link/update URLs to ASCII non-percent hosts without userinfo, controls, whitespace, or `\`; `ProblemReportURL` strips paths/PII (`VignetteCraftDomainTests`). |
| 12 | IP rotation bypassing rate limits | N/A | No server-side rate-limited endpoint. |
| 13 | Forged billing webhooks | N/A | No payments or billing webhooks. |
| 14 | Checkout price tampering | N/A | No checkout or server pricing. |
| 15 | Repeated welcome/referral credit claims | N/A | No credits or referral ledger. |
| 16 | Refund / pricing abuse as free compute | N/A | All image rendering, OCR, and encoding run locally on the user's Mac under `RenderEngine.checkBudget`. |
| 17 | Disposable account chains | N/A | No user account registration. |
| 18 | SSRF in remote file fetchers | **Applicable (Offline decoders)** | Recortia never fetches remote URLs during image/scroll/library import or export (`ImageDecoder`, `LibraryStore`, `LibraryPDFExporter`). Outbound HTTP occurs only on explicit GitHub upload (`api.github.com`) or optional signed Sparkle updates. |
| 19 | Disguised video manifests (`.mp4` in image input) | **Applicable (Decoder/Library)** | `DecodeFormat.sniff` accepts strictly 8-byte PNG or 3-byte JPEG SOI magic bytes; disguised `ftypisom` / `ftypheic` / `AVI` payloads fail closed before `CGImageSource` (`DecodeHardeningTests.spoofedNonImageAndVideoPayloadsRejected`, `LibraryStoreTests`). |
| 20 | Prompt injection via AI agent import | **Partial (Untrusted OS/screen inputs)** | Window titles, OCR text, QR payloads, and clipboard items are strictly data: never interpreted as shell commands, never passed into `DiagnosticsLog`, and auto-redacted before export when opted in (`SensitiveTextTests`). |
| 21 | Deceptive URLs (`../`, `@`, `#`, `//`, `\`) | **Applicable (External links & updater)** | `ExternalLinkPolicy.canOpen` rejects userinfo (`@`), whitespace/controls, non-ASCII/`%` hosts, non-`http(s)` schemes, and now literal `\` (`SEC-45`), covering QR links, uploaded links, problem reports, and Sparkle feeds (`SEC-46`). |
| 22 | External SSRF via hosted media callbacks | **Applicable (Zero external callbacks)** | Zero external image/video fetching; PNG `iCCP`/trailing bytes, JPEG multi-scan/metadata segments, and HEIC `iref`/`thmb`/`auxC` boxes are stripped or rejected locally (`ExportContainerFilter`, `DecodePNGStructure`). |
| 23 | Crafted HEIF/AVIF crashing image decoder | **Applicable (HEIC export / Import)** | Imports block HEIF/AVIF completely before `ImageIO` (`DecodeFormat.sniff`). HEIC exports validate `ftyp`, `iinf`, `infe`, `pitm`, `iref`/`dimg`, `ipco` allowlist, bounded `maxISOBoxes = 4_096`, overflow-safe arithmetic, and unique non-self `hvc1` tiles (`HEICItemGraphTests`). |
| 24 | Malicious SVG / XML memory corruption | **Applicable (Decoder/Library)** | SVGs / XML XXE payloads are rejected outright at magic-byte sniffing in both `ImageDecoder.decode` and `LibraryStore.loadThumbnail` without invoking any XML or SVG parser. |
| 25 | Spoofed formats & decompression bombs | **Applicable (Import & Library)** | `ImportLimits` bounds file size (`128 MiB`), side (`32_768`), pixel area, zlib `iCCP` (`4 MiB`), PNG chunk count (`1_024` non-IDAT), streaming zlib output vs `expectedInflatedSize`, and pasteboard TIFF refusal (`DecodeHardeningTests`, `TrackAPerfGuardTests`). |
| 26 | Legacy video codecs (`.avi`, etc.) | **Applicable (Decoder/Library)** | `AVI`/`RIFF` and all video containers fail closed immediately in `DecodeFormat.sniff` and `LibraryStore.loadThumbnail`. |
| 27 | Spoofed deploy/update notices | **Applicable (Sparkle updater)** | `SparkleUpdateService` stays disabled unless `SUPublicEDKey` (EdDSA) + `https` `ExternalLinkPolicy`-validated `SUFeedURL` exist; forces `SUAllowsAutomaticUpdates = false`, clears/overrides stored Sparkle defaults (`feed`, `download`, `system profile`) and fails closed on mismatch (`UpdaterScenarios`, `check-updater-plist.py`). |
| 28 | Resource exhaustion / abuse via junk files | **Applicable (Library / Export / Preferences)** | `SettingsStore` HMAC-seals side-effect grants against tampering and forces fail-closed auto-masking on invalid blobs (`SEC-29`, `SEC-35`). `LibraryPDFExporter` caps at `100` pages / `200 MP` (`SEC-44`). `RenderEngine.checkBudget` bounds scratch memory (`H6`, `SEC-32`). `FileSink` uses exclusive temp staging with `0700` verification (`SEC-05`). |
