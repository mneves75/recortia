# Recortia — Agent Guide

Native macOS screenshot utility (macOS 26.0+ target, ADR-008; Swift 6 / Xcode 27; `Domain`, `Imaging`, `MacPlatform`, `Features` in `Packages/RecortiaKit` + `RecortiaApp/`).
Read order for tasks: `AGENTS.md` → `SPEC.md` → `IMPLEMENTATION_PLAN.md` → `BACKLOG.json` → `ACCEPTANCE_TESTS.md` → `docs/adr/`.

## Architecture Map (1-line)

`RecortiaApp/` (MainActor root: `App/AppServices.live()`, `AppModel`, `AppPresence`, `SpacePolicy`, `StatusBarController`, `Editor/`, `Capture/`, `Pins/`, `Scroll/`, `Settings/`, `Onboarding/`, DEBUG `E2E/`) → `Packages/RecortiaKit` (`specs/tla/` checks its state machines; `Domain` pure geometry/state machines → `Imaging` `ImageStore`/`PrivacyRenderer`/`ExportPipeline` → `MacPlatform` ScreenCaptureKit/Sparkle/POSIX sinks → `Features`).

> Full invariants (2026-10/11/12 security & performance audits, Space/window qualification, Liquid Glass, TLA+ state machines, appearance controls, and report template) live in `docs/agents/reference.md`.

## Commands & Gates

`./init.sh` resolves Xcode against `TOOLCHAIN.json` (`stable_xcode_baseline`, `27.3 (27C47)`, for local gates, releases and hosted CI).

```sh
./init.sh check --unsigned                       # doctor, E2E-isolation/entitlement regressions, swift format lint, xcodegen freshness, TLA+ specs, package tests, Debug build, pt-BR parity, E2E target
scripts/check-release-build.sh                   # hosted CI: doctor --release, unsigned Release builds, test-only/E2E scans
scripts/test-packages.sh                         # every package test, optimized build (local gate and hosted CI)
swift test --package-path Packages/RecortiaKit --filter <TestNameOrSuite>
python3 scripts/verify-tla.py [Spec...]          # check specs/tla/*.tla with the pinned Everystate; test-packages.sh checks the Swift classes against them
python3 scripts/test-e2e-isolation.py            # E2E sandbox/API isolation guard
./init.sh e2e --lang all [--unsigned]            # real app DEBUG runner (-RecortiaE2E <dir>) -> .scratch/e2e/ (take .scratch/e2e.lock; redirect output to file, no pipe)
gh workflow run e2e.yml --ref <branch>            # the same scenarios on hosted Macs; also runs on pull requests that change the app
scripts/xcodegen.sh generate                     # regenerate Recortia.xcodeproj after project.yml or file moves (never hand-edit pbxproj)
xcrun swift format --in-place --recursive <paths>
scripts/release.sh [--dry-run]                   # owner-only on v<version>[-betaN] tag -> .build/release/ (refuses existing dir)
```

## Critical Invariants & Gotchas

- **Privacy & pixel boundary:** All external exports (save, copy, drag, pin, print, upload) go through `ExportPipeline` → `ShareSnapshot`; never write raw `ImageAsset` to pasteboard, drag, disk, or network. Secure redaction (`RED-01..05`) replaces source pixels before any resample/effect/framing. `Domain` must stay free of AppKit (`ArchitectureBoundaryScanTests`). `RecortiaFixtures` never imports `Imaging`.
- **Fail-closed consent & locks:** Preferences with `grantsSideEffects` or active seals fail closed to automatic redaction on `.unverifiedConsent`/corrupted/future-schema blobs; new preference enum cases use optional `…Choice` keys. `GitHubUploader` requires `private && visibility == "private"`; pending automatic exports cancel on `.screenLocked` and `.sleeping`. `SparkleUpdateService` overrides stored Sparkle settings and disables automatic updates (`SUAllowsAutomaticUpdates = false`).
- **Windows, Spaces & Presence:** Every window needs a `SpacePolicy` (normal windows follow active Space + fullscreen-auxiliary; panels/pins join all Spaces). Settings uses AppKit `SettingsWindowController` (never SwiftUI `Settings`). `AppPresence` keeps app accessory at launch and regular while any switchable window exists (`StatusBarController` owns menu bar; `QuitAfterLastWindow` handles last-window termination). Pins are normal-level by default (Keep on Top opt-in). Multi-monitor overlays (`OverlayWindow`) override `constrainFrameRect`, disable restoration/autosave, resolve shared display edges inclusively (`ScreenChoice.containsInclusive`), keep active drags untouched on hover/async snap refreshes, and mirror/reset cross-display drags without `NSScreen.main`.
- **UI, Liquid Glass & Appearance:** Borderless panels place `NSGlassEffectView` as a bottom sibling (`LiquidGlassBackdropView`), never wrapping SwiftUI in `contentView`; no macOS 27-only APIs while target is 26.0. Editor toolbar bridges via `sceneBridgingOptions = [.toolbars]` with all items visible at 980 pt width. Every new surface needs a `-dark` companion under `ChromeAppearance` + `appearance-contrast` (3:1 seam marks).
- **Safety & testing bans:** Synthetic fixtures only—never commit real screenshots, logs, or credentials; never change `com.apple.symbolichotkeys` or TCC/SIP/Gatekeeper; never name competing commercial screenshot products in code/docs/commits (`docs/handoff/` stays untouched except that ban). Never hand-edit `tests.json` (`scripts/hosted-status.py <commit>` writes what hosted CI concluded for that commit). `E2E` never touches real screen, general pasteboard, app defaults, keychain, or global hotkeys.
- **Rules before single tests:** After a bug, write the rule that stops every bug like it: a type, a line in `SourceRuleTests` (its list says where each risky call may stand), a property over random input, or `E2ELayoutAudit`, which checks every E2E picture. `StoredFormatTests` compares what is saved with a recorded format; change that record only on purpose. Draw through `RenderRaster.withContext`: its lock avoids a Core Graphics color race. Warnings are errors. See `docs/specs/regression-guardrails/README.md`.
- **Toolchain & reporting:** Set `DEVELOPER_DIR` explicitly when selecting Xcode. End substantial implementation reports with the required 8-field block (`Task / requirement IDs`, `Changed files`, `Behavior delivered`, `Exact commands and environment`, `Passed checks and evidence paths`, `Failed or unrun checks`, `Known limitations / remaining risks`, `Next eligible task`).

## Library refresh (ADR-015)

Keep Library action targets in visible row order after every filter, selection and scan change.
Act on a row only while its path holds the file it showed (`LibraryStore.ScanIdentities`), checked on the
descriptor that is read.
See `librarySelectionTransitions`. Keep row identity local to consecutive scans of one folder. Test unchanged files and same-name
replacements separately. A folder switch must invalidate the previous folder’s Undo records.
Thumbnail tasks and ready images belong to that same scan identity. Retire stale entries before
accepting late results. See `LibraryThumbnail.tla` and `libraryThumbnailLifecycle`.
Captures are written and listed off the main actor. A scan older than the current listing is
stale and runs again. Each copy holds one `ExportLease` from its capture
(`ExportCoordinator.beginLibraryCopy`) until the write claims it. Whatever withdraws permission
revokes it in the same turn. Never issue a second lease or re-check a setting before the write.
Report a copy that fails while its lease is active. Copies are always PNG.
Release a capture's pixels through `ExportCoordinator.afterLibraryCopy`, never while a copy may read them.
See `LibraryArchive.tla`, `libraryArchiveInterleavings` and `withdrawalRevokesLibraryCopy`.

## Where to Look

- **Deep reference (audit invariants `0.16.1`–`0.24.0`, F-1 fonts, Space/E2E rules, report template):** `docs/agents/reference.md`
- **Specs, contracts & decisions:** `SPEC.md`, `THREAT_MODEL.md`, `TOOLCHAIN.json`, `docs/architecture/module-contracts.md`, `docs/adr/`, `docs/specs/`
- **Project workflow & state:** `IMPLEMENTATION_PLAN.md`, `BACKLOG.json`, `ACCEPTANCE_TESTS.md`, `CHANGELOG.md`, `docs/agents/{issue-tracker,triage-labels,domain}.md`
