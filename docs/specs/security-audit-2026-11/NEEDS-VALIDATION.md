# Recortia Security Audit — Needs Validation Leads (2026-11)

The five source-grounded leads below could not be conclusively resolved within single-user local source/unit-test boundaries. Per audit policy, **no severity is assigned** and none is claimed as a confirmed vulnerability until its exact blocker is resolved.

---

## SEC-23 — Sandboxed `NSFilePromiseReceiver` Out-of-Container Destination URL

- **Affected Boundary:** Drag-and-drop IPC (`NSFilePromiseReceiver` → unsandboxed Recortia `DragOutProvider` → `FileSink`).
- **Repository Trace:**
  - `entrypoint` — `Packages/RecortiaKit/Sources/MacPlatform/DragOutProvider.swift:58` (`filePromiseProvider(_:writePromiseTo:completionHandler:)`)
  - `sink` — `Packages/RecortiaKit/Sources/MacPlatform/DragOutProvider.swift:66` (`FileSink().save(snapshot, to: url, overwrite: false)`)
- **Verified Source Evidence:** `DragOutProvider` now routes every promise write through `FileSink().save(..., overwrite: false)` (`d0768a0`), preventing symlink traversal (`O_NOFOLLOW`), non-file URLs, and overwrite of existing files. However, if macOS 26/27 AppKit/`pboard` permits a sandboxed receiver to pass an arbitrary writable non-existent path outside its own sandbox container to an unsandboxed provider, Recortia could still write a new image file at that path.
- **Exact Blocker:** Whether macOS 26/27 AppKit/`pboard` restricts `NSFilePromiseReceiver` destination URLs to the receiver's sandbox container is an OS-runtime property that cannot be determined from Recortia source alone.
- **Bounded Local Validation Plan:** Build a minimal disposable sandboxed macOS test receiver app, drag a synthetic capture from Recortia into it while the receiver requests a new path inside a disposable scratch directory outside its container, and observe whether AppKit rejects the promise URL or delivers it to `DragOutProvider`.

---

## SEC-24 — Sparkle 2.10.1 Binary XCFramework Signature, Redirect & Release-Note Enforcement

- **Affected Boundary:** Software updater (`appcast.xml` / HTTPS enclosure → `SparkleUpdateService` → Sparkle 2.10.1 binary XCFramework).
- **Repository Trace:**
  - `entrypoint` — `RecortiaApp/Info.plist:52` (`SUFeedURL`, `SUAutomaticallyUpdate`, `SUAllowsAutomaticUpdates`, absent `SUPublicEDKey`)
  - `propagation` — `Packages/RecortiaKit/Sources/MacPlatform/SparkleUpdateService.swift:136` (startup preference override & fail-closed verification)
  - `sink` — `Packages/RecortiaKit/Sources/MacPlatform/SparkleUpdateService.swift:212` (`SparkleEngine` delegate callbacks)
- **Verified Source Evidence:** Recortia refuses to instantiate Sparkle while `SUPublicEDKey` is absent, validates `displayVersionString` strictly (`fc5a396`), overrides Sparkle's stored feed/profile/download defaults before start, and enforces `SUAllowsAutomaticUpdates == false`. The underlying Sparkle 2.10.1 binary XCFramework's runtime rejection of unsigned/DSA-only enclosures, HTTP downgrades/redirects, and WebView JS/network isolation in release notes is not observable in source-only tests while `SUPublicEDKey` is unset.
- **Exact Blocker:** Live Sparkle runtime enforcement requires a provisioned test EdDSA key and signed test bundle running against a local loopback appcast server.
- **Bounded Local Validation Plan:** Before provisioning production `SUPublicEDKey`, run a local loopback HTTPS test suite against a disposable EdDSA-signed build verifying: (1) unsigned and DSA-only enclosures fail closed, (2) HTTP redirect / downgrade fails closed, (3) HTML release notes execute no remote loads/JS, and (4) tampered Sparkle `UserDefaults` values are overridden or fail closed at startup.

---

## SEC-25 — Simultaneous Keychain `SecItemUpdate` and `SecItemDelete` Failure Replay Window (`THREAT_MODEL.md:107`)

- **Affected Boundary:** Same-user preferences integrity (`SettingsStore` → `KeychainPreferenceIntegrity` → macOS Data Protection Keychain).
- **Repository Trace:**
  - `entrypoint` — `Packages/RecortiaKit/Sources/MacPlatform/KeychainPreferenceIntegrity.swift:116` (`DataProtectionSealStore.save`)
  - `sink` — `Packages/RecortiaKit/Sources/MacPlatform/KeychainPreferenceIntegrity.swift:136` (`DataProtectionSealStore.remove`)
- **Verified Source Evidence:** When rotating the preference-seal generation fails in `SecItemUpdate`, Recortia attempts `SecItemDelete` to invalidate all prior sealed blobs (and now logs unexpected delete errors via `Self.log.error` per `SEC-18`). If both `SecItemUpdate` AND `SecItemDelete` fail persistently against the real Keychain, an older sealed blob could theoretically remain valid across a restart.
- **Exact Blocker:** Dual persistent `SecItemUpdate` + `SecItemDelete` failure against live macOS Securityd cannot be reliably triggered without platform-level Keychain fault injection.
- **Bounded Local Validation Plan:** Exercise an injected Keychain fault-simulation harness (or dedicated test account with locked/read-only keychain state) verifying that simultaneous update+delete failure leaves side-effect consent disabled across restart without silently re-admitting prior blobs.

---

## SEC-26 — External GitHub Branch/Tag Protection, GitHub Pages, and Self-Hosted Runner Isolation

- **Affected Boundary:** Repository CI/CD and release distribution infrastructure (`.github/workflows/ci.yml`, `SUFeedURL` GitHub Pages host, `xcode-27` runner).
- **Repository Trace:**
  - `entrypoint` — `.github/workflows/ci.yml:1` (CI workflow running `scripts/check.sh --unsigned` and `scripts/check-release-build.sh` on `xcode-27`)
  - `sink` — `RecortiaApp/Info.plist:57` (`SUFeedURL: https://mneves75.github.io/recortia/appcast.xml`)
- **Verified Source Evidence:** Repository scripts now enforce annotated tags, `origin/main` ancestry, explicit `TeamIdentifier`/`Authority`, DMG signature verification, and locked SwiftPM resolutions (`b771b6b`). External GitHub control-plane settings (`protect-main` ruleset, tag protection rules, `gh-pages` branch/environment deployment restrictions, and whether the `xcode-27` runner is ephemeral or isolated from untrusted fork PRs) cannot be proven from local git files.
- **Exact Blocker:** Control-plane settings live in GitHub account/repository configuration and runner host infrastructure outside the repository tree.
- **Owner-Observed Deployment Plan:** Maintainer inspects GitHub Settings for `mneves75/recortia` to confirm: (1) `main` and `v*` tag rulesets block force-push/deletion and require `check`, (2) GitHub Pages deployment restricts publication to maintainer-controlled workflows/branches (especially before shipping `SUPublicEDKey`), and (3) `xcode-27` self-hosted runner requires maintainer approval for external fork PRs and holds no signing/notarization keys.

---

## SEC-27 — Physical Multi-Account / Non-APFS `FileSink` & Live macOS 26/27 Space/TCC Qualification (`THREAT_MODEL.md:69`)

- **Affected Boundary:** Multi-user local filesystem (`FileSink`) and live macOS WindowServer/TCC (`SpacePolicy`, `ScreenCaptureService`, `LiveAutoScroll`).
- **Repository Trace:**
  - `entrypoint` — `Packages/RecortiaKit/Sources/MacPlatform/FileSink.swift:699` (`Stage.init` private staging and descriptor-bound publish)
  - `sink` — `RecortiaApp/App/SpacePolicy.swift:1` (Space/fullscreen-auxiliary window policy)
- **Verified Source Evidence:** Synthetic unit and volume tests verify `FileSink` descriptor pinning, `0700` staging, ACL preservation, and exFAT/FAT32 leftover reporting, while `SpacePolicy` and `AppPresence` pass synthetic E2E checks. Physical cross-account permission enforcement on shared volumes (APFS, exFAT, SMB) and live macOS 26.0 / 27.x Space, fullscreen, TCC, and VoiceOver behavior remain unverified in single-user synthetic runs.
- **Exact Blocker:** Requires two distinct macOS user accounts, mounted non-APFS/network volumes, and physical macOS 26.0 + 27.x desktop hardware.
- **Owner-Observed Deployment Plan:** On a dedicated test Mac with two local accounts and an exFAT/SMB volume, verify cross-account read denial on private APFS staging files, leftover reporting on exFAT/SMB, `scripts/space-probe/run.sh dynamic`, fullscreen Space non-switching, and live Screen Recording / Accessibility revocation recovery on macOS 26.0 and 27.x.
