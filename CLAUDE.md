# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

@AGENTS.md

`AGENTS.md` is the canonical agent contract; read it first, then the task in `IMPLEMENTATION_PLAN.md`
and `BACKLOG.json`, and the matching requirements and cases in `SPEC.md` and `ACCEPTANCE_TESTS.md`.

## Commands

`./init.sh` resolves the installed toolchain against `TOOLCHAIN.json` and then runs an existing
suite, so no gate can run under an unreviewed Xcode by accident. It prefers the reviewed stable
baseline and falls back to the recorded release candidate, announcing that it is development
evidence only. On 2026-11-01 the installed Xcode 27.2 (27B52) is the stable baseline; no release
candidate is recorded.

- Full gate: `./init.sh check --unsigned` (doctor, E2E-isolation and parsed Release-entitlement regression controls, deployment-target agreement (ADR-008) among the script regressions, gate inventory, strict `swift format lint`, generated-project freshness,
  all package tests, Debug build, pt-BR coverage of every extracted string, E2E target build); drop `--unsigned` when the signing identity is available.
- Release check (hosted CI): `scripts/check-release-build.sh` (doctor `--release`, unsigned Release builds of Recortia and RecortiaE2E, scans for test-only code and the E2E runner).
- One package test: `swift test --package-path Packages/RecortiaKit --filter <TestNameOrSuite>`.
- Formal TLA+ state-machine check: `python3 scripts/verify-tla.py --tlc` (model-checks `specs/tla/*.tla` with fail-closed state/invariant verification).
- Focused capture and framing acceptance: `./init.sh e2e --lang all --unsigned --only quick-actions,auto-redaction,framing-presets,inspector-context,pins,pin-on-top`
  with the shared native-test lock and an idle, unlocked console. Keep the provenance for each run.
- End-to-end: `./init.sh e2e --lang all` runs the doctor, then the DEBUG scenario runner
  (`-RecortiaE2E <dir>`) through the real app, and writes screenshots, `report.json` and
  `provenance.json` under `.scratch/e2e/<time>-<pid>/`; `--no-build` requires matching
  provenance. The runner
  never touches the real screen, general pasteboard, the app's user defaults, or keychain (in-memory
  settings and integrity key; shortcut assignments only in its own `dev.mvneves.Recortia.E2E` domain,
  cleared at start, with a fake list of macOS shortcuts and a Carbon-free probe) and installs no
  global shortcut handler; keep it that way.
  `AppModel`'s message presenter defaults to native alerts; the harness records those messages
  instead of entering a modal loop or opening System Settings. This does not prove real alert
  interaction, TCC prompting, or live permission behavior.
- Release (owner): tag `v<version>[-betaN]`, then `scripts/release.sh` → `.build/release/<version[-betaN]>/`
  (fresh checkout, gate, notarized DMG, manifest with dependencies); it refuses an existing output
  directory rather than deleting retained artifacts; `--dry-run` skips tag/gate/notary and writes a
  unique `<version>-dev-<time>-<pid>` directory;
  `scripts/check-release-binary.sh` fails if the DEBUG-only E2E hook reached a binary.
- Local signed installation and version updates: follow `AGENTS.md`'s artifact checks and
  version-ownership rules. Current candidate and installation evidence live in BACKLOG; README's
  download links point to published versions.
  Record the installed bundle and running process separately when preserving an open session.
- After adding or moving source files, or editing `project.yml`: `scripts/xcodegen.sh generate` and commit
  the regenerated `Recortia.xcodeproj` (never hand-edit the pbxproj).
- Format: `xcrun swift format --in-place --recursive <paths>` (config in `.swift-format`).

## Architecture

- `RecortiaApp/` (MainActor default isolation): composition root in `App/` (`AppServices.live()`
  adapts Features protocols to Imaging/MacPlatform; `AppModel` owns feature models and windows),
  plus `Editor/`, `Capture/`, `Pins/`, `Scroll/`, `Settings/`, `Onboarding/`, and DEBUG-only `E2E/`.
- `Packages/RecortiaKit`: `Domain` (typed geometry spaces, `Document`, `DocumentSession` undo and
  privacy epoch, state machines, `ShareSnapshot` with a `package` init) → `Imaging` (bounded
  decode, `ImageStore` — the only holder of raw pixels — `PrivacyRenderer`, `ExportPipeline`, OCR,
  QR, `ScrollStitcher`) → `MacPlatform` (ScreenCaptureKit, permissions, sinks, input) → `Features`
  (main-actor models + service protocols). `RecortiaFixtures` generates synthetic test inputs and
  must never import Imaging.
- Invariants: every save, copy and drag, including from a pin, goes through `ExportPipeline` →
  `ShareSnapshot` (`ShareSnapshotConstructionTests` enforces it); a pin itself shows the sanitizing
  renderer's output, never raw pixels; secure masks fill source pixels before any
  resample or effect (RED suite with planted controls); async results are accepted only while
  request identity, revision, and privacy epoch still match.
- Contracts between modules: `docs/architecture/module-contracts.md`. Decisions: `docs/adr/`.
- Text appearance: `Imaging.TextLayout` shares public system fonts/geometry across selection,
  native editing and export. Only its exact two font-class AppKit imports are allowed in Imaging.
  Propagate typed text-layout failures; clear partial native canvas output before reporting.
  Measure with the actual annotation style and use the shared passive background during input.
  Keep `text-font-designs`, `text-decorations`, `text-layout-failure` and `appearance-contrast` in
  bilingual E2E;
  AGENTS.md owns the clipping, composition and mixed-background control invariants.
- Region-selection panels receive keyboard focus without activating the app; synthetic
  foreground/activation checks supplement the physical shortcut/Space matrix (CAP-01).
- Capture completion shows an ordinary fullscreen-auxiliary editor even when cooperative
  activation is delayed or declined. Layout precedes canvas focus. Keep `editor-presentation`
  in bilingual native E2E; its synthetic window state does not qualify physical Spaces.
  The owned-foreground control must pass before native qualification; preserve historical
  failures and current acceptance separately in `docs/specs/native-window-qualification/`.
- Window presence (ADR-007): `RecortiaApp/App/AppPresence.swift` makes the app regular while a
  switchable window (normal/modal level, shown or minimized; pins included) exists and accessory
  otherwise. Present ordinary windows through `AppPresence.present(_:)`; pins are normal-level
  windows by default so AltTab lists them (Keep on Top is opt-in; keep `pin-on-top` in bilingual E2E). Opening the app shows onboarding or Settings (`LaunchKind`,
  `LaunchWindow`); "Open at login" stays silent once onboarding is complete. Keep `window-presence` and
  `launch-presentation` in bilingual E2E. With "Keep running in the menu bar" off, the last real
  close requests termination after pending exports (AGENTS.md); keep `last-window` and
  `automatic-save-settings` in bilingual E2E.
- All desktops: `RecortiaApp/App/SpacePolicy.swift` owns window Space behavior (windows follow
  the active Space, panels join all Spaces; `SpacePolicyMonitor` is a safety net for framework
  windows like About) and `ScreenChoice.swift` picks screens. Settings is an AppKit window
  (`Settings/SettingsWindowController.swift`), not a SwiftUI `Settings` scene, whose window
  switched Spaces in 0.10.1. `scripts/space-probe/` is the physical probe; rerun it, and check
  the installed app over a fullscreen Space, when changing any of these files.
- Quit goes through `AppModel.shouldTerminate()`; unexported edits need confirmation.
  Imports admit synchronously (`ImageImporter.admit`) before reading any bytes, drops included.
- Pipe-free E2E: redirect `scripts/e2e.sh` output to a file; a pipe stays open for the
  runner watchdog's 300 s sleep. On a shared Mac hold `.scratch/e2e.lock` around the run
  (AGENTS.md); locked-console or in-use foreground results are void.
- GitHub upload consent is session-versioned; capture-to-batch-to-sink carries the original
  identity, so revocation and restoring the same preferences cannot revive an old intent.
  The automatic batch itself is decided at capture (`automaticExportPlan`); live per-step checks stay.
- Editor chrome (FP-045): `Editor/EditorInspectorView.swift` (Format and Image tabs) and
  `EditorToolbarContent` in `Editor/EditorRootView.swift`, bridged into the window by
  `EditorWindowManager.swift`; AGENTS.md owns the warning, toolbar-width and screenshot invariants.
  Keep `inspector-context` and `editor-toolbar` in bilingual E2E.
- Appearance: `ChromeAppearance` in `E2E/Scenarios+Appearance.swift` judges the light and dark
  rendering of every surface; give a new surface its dark companion (AGENTS.md).
- Import admission and canvas keyboard ownership follow the corrective contract in `AGENTS.md`.
  `ImageImporter` is shared by the app and every editor; drop providers run only after admission.
  Keep the real-app synthetic `import-admission` and `canvas-focus` scenarios in EN/PT-BR runs.
- 0.16.1 performance & security invariants (`AGENTS.md`, `docs/specs/performance-2026-11/results.md`,
  `docs/specs/security-audit-2026-11/REPORT.md`): `DirectPNGEncoder` opaque streaming RGB24/palette
  PNG path; `EditorCanvasBackingCache` keyed by monotonic `renderSerial` + `privacyEpoch` (never
  `ObjectIdentifier(CGImage)`); `DecodePNGStructure` chunk allowlist + 4 MiB `iCCP` cap +
  `ImportLimits.maxSide = 32_768`; sealed `grantsSideEffects` + `hasActiveSeal`; `FileSink` stage
  validation & `DragOutProvider` delegation; `GitHubUploader` `visibility == "private"` +
  `uploadTask` cancellation; and `AppModel` lock-time pending auto-export cancellation preserving
  ADR-006 post-PUT alerts (`"OK"` Return default, `"Open Link"` second) and Automatic Pin focus.
- 0.17.0 parity & security invariants (`docs/specs/reference-gap-2026-11/spec.md`,
  `docs/specs/security-audit-2026-11-30/REPORT.md`): `vImageBoxConvolve_ARGB8888` blur with real
  temp-buffer budget accounting; `CanvasSnapping` (Command bypasses snapping in exact-geometry
  tests); `SettingsStore` forces masking on corrupted/future-schema blobs whenever a seal exists;
  `DecodePNGStructure` enforces zero-length `IEND` and truncates trailing bytes before ImageIO;
  `ImageInput.readPasteboard` rejects TIFF-only clipboards without materializing TIFF bytes;
  `LiveAutoScroll` rechecks `automaticScrollingEnabled` before posting and `AppModel` cancels
  pending automatic exports on both `.screenLocked` and `.sleeping`; AX walks verify
  `AXUIElementGetPid` on children and scrollbars; `scripts/xcodegen.sh` re-verifies cached zip and
  unpacked files against `TOOLCHAIN.json`; and `scripts/release.sh` enforces annotated tag on exact
  advertised `origin/main`, TeamIdentifier/Authority, and DMG `codesign --verify --strict`.
- Library (ADR-015 and its 0.20.0 amendment): `AppModel.archiveToLibraryIfEnabled` waits for
  `EditorModel.libraryArchiveBaseline()`; `LibraryModel` runs disk steps on the `LibraryWorker`
  actor; moves are `RENAME_EXCL`; `.recortia-library.json` is untrusted input; tests and E2E inject
  `LibraryStore.Trasher`. Keep `library` in bilingual E2E.

## Repository facts

- GitHub `mneves75/recortia`, default branch `main`, squash-only PRs; push over SSH.
- Test fixtures are synthetic; never commit real screenshots or content-bearing logs.
- Owner-only steps: Screen Recording/Accessibility grants, Automation Mode for XCUITest,
  notarization credentials (`asc notarization`), the "Recortia Developer ID" provisioning
  profile that Release signing needs for the keychain access group, and publishing.
- `docs/handoff/` is the original handoff. Do not update it, except to keep it free of third-party
  product names (2026-10-16).

## Agent skills

Feature discovery specs/tickets are tracked in `docs/specs/feature-discovery/`; the canonical
contract in AGENTS.md defines replay, real-control E2E and reference-evidence boundaries. New
feature specs stay in tracked `docs/specs/<feature>/`; GitHub continues to handle bug triage.

FP-034 curved-arrow implementation/qualification is tracked in `docs/specs/curved-arrows/`.
Follow its canonical geometry and native-gate rules in AGENTS.md. Preserve the historical FP-034
capture-focus FAIL and its evidence there; passing curve checks does not qualify release or
installation. The 0.13.0 tagged tree later passed the full synthetic suite (52/52 per language),
which does not qualify physical Spaces or TCC.

### Issue tracker

GitHub Issues in `mneves75/recortia` via `gh`; planned FP-xxx tasks stay in `BACKLOG.json`. See `docs/agents/issue-tracker.md`.

### Triage labels

Default five roles: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Read `docs/adr/` and `docs/architecture/module-contracts.md`; consult root `CONTEXT.md` if it
exists. See `docs/agents/domain.md`.
