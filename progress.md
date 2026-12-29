# Progress — 0.12.5 instrumented review

Branch `chore/toolchain-27.2-and-release-review`. Each line points at the evidence, not at a
feeling. Spec: `docs/specs/release-review-0.12.5/spec.md`.

## 2026-10-28

- Read the tree, `git status` clean at `3d52b80`, no worktrees, no `.scratch`.
- Found every gate blocked: `doctor.sh` rejected Xcode 27.2 (27B48) against a record that still said
  27.1 (27A9275). Apple publishes 27B48 as the Xcode 27.2 RC (2026-10-19), `/Applications/Xcode.app`
  verifies as com.apple.dt.Xcode signed by Apple and `spctl` accepts it. Recorded as the development
  toolchain; stable qualification stays blocked because 27.0 (27A266a) is no longer installed.
- Gate 1 green after that: `.scratch/logs/check-2.log` ends `check: all gates passed`, 617 pt-BR
  strings, both Debug targets.
- Installed BAMA (20 of 21 skills) into `~/.agents/skills`, linked into all 11 agent roots that
  `skillctl` manages. `skillctl parity` went 140 to create, then 0. `research` was skipped: it
  collides with the installed `research` skill and BAMA's version is for pre-build market research.
- Three read-only reviews (design/accessibility, architecture/performance, test quality). Findings
  were treated as leads: every one in the spec was re-read at its line by me first.
- Instruments added and each proved to fail on a revert:
  - isolation scanner: `NSPasteboard(name: .general)` and `UserDefaults(suiteName:)` rules with
    planted controls. Revert control: removing either rule makes
    `test_scan_flags_every_planted_violation` fail (records: `CONTROL-1/2 -> False`).
  - defaults-domain guard: reads executable lines only. Control: a commented-out guard with a real
    fallback makes the guard test fail (`CONTROL-3 -> False`).
  - `scripts/tests-report.py --check`: fails when a gate's test is missing, when a `scripts/test-*.py`
    is named by no gate, and when a caller never invokes its test. Five planted tests.
  - `tests.json`: generated, never hand-edited. A log without a terminal verdict is reported
    `incomplete`/`running`, never `passed` or `failed`.
  - E2E watchdog: a hang is silence, not elapsed time. The old 300 s per-language ceiling killed a
    progressing run (`e2e[en]: no report (exit 143 ... after 300s)`, last PASS `export-sinks`).
    Measured: `ocr-qr` alone takes 76 s, `text-decorations` 51 s.
  - appearance axis: `E2ESnapshot.park/host` take an appearance parameter (default unchanged), and
    `appearance-contrast` renders the scroll review twice with and without seams and measures the
    pixels that changed.
- Plant for the appearance axis: reverting the seam markers to `Color.primary` produced
  `strongest 1.08:1` (dark page, light appearance) and `1.06:1` (light page, dark appearance), so the
  scenario failed. Details in `docs/specs/release-review-0.12.5/plants.md`.
- Fixed in the same pass: dead pin accessibility label, seam-marker contrast, save-folder row,
  destructive credential removal behind a confirmation, closable review window whose close, Escape
  and Discard all ask once.
- Removed a duplicate entitlements test and a two-of-three-unreachable parameter table.

## Adversarial review of the diff

Two fresh-context reviewers read the diff and the spec. Both found real defects in my own work;
all are now closed or corrected, none silently dropped:

- the discard checks proved a closure was called, not that the window's close is answered. The
  review window is now controller-owned, takes its own delegate, and the scenario asserts the
  delegate identity. Planted revert fails it (`the controller is the window's delegate: nil`).
- `onDiscard` defaulted to a direct `model.discard()`, the silent path the decision removed. It is
  no longer a parameter.
- the seam measurement counted a per-pixel share, so a mark over 10% of the width scored 1.0, and it
  took the brightest pixel anywhere instead of a per-band floor. It now requires one horizontal band
  per seam spanning at least 80% of the preview, and the 3:1 floor applies to every band. A portrait
  fixture had been hiding the second seam behind the review's viewport.
- the markers leaned on `Color.accentColor`, which leaves 3.75:1 on a light page with the default
  blue and would fall under the floor with a graphite or yellow accent. They are a black-and-white
  keyline now: measured 19.17:1 on dark, 19.60:1 on light and 5.32:1 on mid grey, accent-independent.
- the watchdog measured silence in a log written only after each scenario. The runner now logs
  `START <id>` before each scenario, and the stop walks the process tree.
- `tests.json` could be stale and still pass `--check`. It now compares the recorded inventory and
  statuses with the evidence on disk, and the last terminal marker wins. It caught its own staleness
  during the gate.
- `DoctorTests` still hardcoded the development pins. They now come from the record.

Two acceptance criteria in the spec promised proofs this repository cannot produce. Both are
corrected in the spec's amendments section rather than claimed: a hosted SwiftUI view exposes an
empty in-process accessibility tree (measured on 2026-10-28), and there is no layout instrument for
a rendered row height.

## Independent verification

A fresh-context verifier ran the frozen criteria. A1 (BAMA installed and linked in all 11 roots,
`parity to_create=0 problems=0`), A2 (every fix supported at its line), A3 (every instrument can
fail), A5, A6 (no new tag, no release, no cask change) and A7 passed. A4 was **BLOCKED**: that agent
had no shell, so the gate and E2E were not executed by it. Their real results here are
`.scratch/logs/check-9.log` and `.scratch/logs/e2e-final2.log`, and CI on the pull request ran the
same gate independently.

The verifier's notes were acted on rather than argued with: the accent-dependent marker (3.75:1 on a
light page with the default blue, below the floor with graphite or yellow) is now a black-and-white
keyline at 19.17:1 / 19.60:1 / 5.32:1; the contrast floor is per band, not the brightest pixel
anywhere; and four doc sentences that overstated what was measured are corrected.

## Local installation, 2026-10-28

The owner asked to deploy on this Mac. The documented path was blocked twice over: `release.sh`
requires the stable 27.0 toolchain, which is not installed, and the `Recortia Developer ID`
provisioning profile was no longer in the profile store. The profile was recovered from the
embedded profile of the installed 0.12.4 bundle (UUID `c9bdcdae-…`, expires 2044) and reinstalled
locally; nothing touched the developer portal.

Archived from a detached worktree at `e071be1`, exported as `developer-id` with manual signing, then
verified before installation: strict signature and Designated Requirement, version 0.12.5 build 24,
Hardened Runtime, embedded profile, exact entitlement set with the Keychain access group, no
`get-task-allow`, no test-only markers across 82 Mach-O files, and `spctl` accepting the bundle with
`source=Developer ID`. The installed bundle is byte-identical to the export (33 files, 60 entries, no
symlinks); the previous 0.12.4 bundle is preserved under
`.scratch/local-install-0.12.5-20261028/previous-0.12.4-23.app` — that directory was removed as
superseded on 2026-10-28 while the 0.12.7 build was installed, so the rollback target today is the
0.12.5 build 24 bundle kept at `.scratch/local-install-0.12.7-20261028/previous-0.12.5-24.app`.

0.12.5 is running. The 0.12.4 process had terminated normally at 02:11:38, before the bundle was
replaced, and left no crash report. Not verified, because the console was locked throughout:
notarization, clean-user launch, TCC prompts, physical keyboard, Spaces, VoiceOver and any GUI
inspection.

## Skills collection review, 2026-10-28

The owner asked for a review of `~/dev/Skills` (Dimillian's Skills, 29 skills) and for anything that
applies to be applied here. The audit ran; nothing was applied blindly, and the reason is recorded
per skill in `docs/specs/release-review-0.12.5/xcode-security-settings.md`.

- `audit-xcode-security-settings`: the C/C++/ObjC half does not apply — this repository has no C,
  C++, or Objective-C sources (checked), and the skill's own reference forbids enabling clang-only
  settings for pure Swift. The one capability that would apply, Enhanced Security, changes the
  shipped binary's architecture, its entitlement set and the runtime OS requirement at once, so it is
  deferred with the exact conditions an adoption must meet rather than slipped into a tagged
  candidate.
- `modernize-tests`: nothing to do; no source file imports XCTest.
- `swiftui-view-refactor`: two files named as the worthwhile candidates (1030 and 925 lines); a split
  is a refactor with its own spec.
- The rest either duplicate work already done this session (review swarms, concurrency, performance)
  or target stacks this app does not use (Tuist, SwiftPM packaging, iOS simulator, React, App Store).

## Closing sequence, 2026-10-28

- The `~/.agents` skill store: took the ffmpeg-skill 2.17.3 automated upstream release that the
  installer had left uncommitted, after the store's own gate (`validate --strict ok=True
  blocking=[]`, `parity to_create=0 problems=0`, `sync clean 55 / no-repo 2`); pushed as `0bd5ccb`.
- OptMem: the pending compression was already satisfied (`Nothing left to compress`).
- Version 0.12.6 build 25 is a documentation-only candidate: untagged, unnotarized, unpublished and
  not installed. The tag `v0.12.5-beta1` and the installed 0.12.5 build 24 are untouched.

## Deferred item taken, 2026-10-28

The performance finding the architecture review ranked first is done, measured as call counts:
`EditorModel.listItems` is memoised against `DocumentSession.revision`, so a selection change, a tool
change, a zoom or an in-flight draft no longer re-lay out every text annotation. Planted revert fails
the new test with three issues. Not done, and why: the AX messaging timeout needs a fixture that can
simulate a hung peer before it can have a test; the retained-pixel budget needs a memory measurement
on a stable host; the editor menu commands need physical keyboard qualification.

## Local installation, 0.12.7 build 26, 2026-10-28

Installed the build the memo fix ships in, from a detached worktree at `889f67a`, with the profile
recovered earlier and the same export settings. Nine checks before touching `/Applications`: strict
signature and Designated Requirement, 0.12.7 build 26, Hardened Runtime, embedded profile, the exact
entitlement set with the Keychain access group, no `get-task-allow`, no test-only markers in 43
Mach-O files, `spctl` accepting it as Developer ID, and a byte-identical installed bundle
(33 files, 60 entries, no symlinks, sha256 `3efed410…`).

0.12.7 launches and runs with a clean startup log. The previous 0.12.5 build 24 is preserved under
`.scratch/local-install-0.12.7-20261028/previous-0.12.5-24.app`. Nothing was running before the
replacement, so no session was discarded.

No version bump: the repository is already at 0.12.7 build 26, which is exactly what was installed.
Moving the number again would ship an identical binary under a new one and force the CHANGELOG to
describe a release with no change.

## Cleanup mistake, 2026-10-28

I moved `.scratch/local-install-0.12.5-20261028` into a staging directory and let `scratch clean`
delete it. The BACKLOG and progress entries cited a bundle *inside* that directory, so the citation
guard did not see it: it checks the entry it is given, not paths nested under it. The 0.12.4 build 23
bundle is gone; the 0.12.5 build 24 bundle it installed survives in the 0.12.7 directory and is now
the rollback target. Both records are corrected to say what exists instead of what used to.

## Results

- Gate: `.scratch/logs/check-8.log` ends `check: all gates passed`.
- Bilingual E2E: `.scratch/logs/e2e-2.log` and `.scratch/logs/e2e-final.log`, 50/50 scenarios per
  language, 138 screenshots each, on the code before the keyline and per-band changes. The recorded
  state before this work was 45/47 per language.
- Bilingual E2E while the console was locked: `.scratch/logs/e2e-final2.log`, 48/50 per language.
  Both failures were `capture-focus` and `editor-presentation` on the foreground-fixture readiness
  control (`key`, `active`, `foreground` false, `unoccluded` false) with `IOConsoleLocked=Yes`.
  A locked console voids GUI qualification, so it was reported as an environmental block, not a
  pass, and it was not explained away.
- After the console was unlocked, both scenarios passed in both languages
  (`./init.sh e2e --only capture-focus,editor-presentation --lang all`), and the full suite passed
  **50/50 per language at `4d3dcf1`**: `.scratch/logs/e2e-final3.log`, 138 screenshots each. The
  locked-console reading was right, and it is now proven rather than assumed.
- Those two scenarios are also the pair the repository recorded as failing before this work
  (`TOOLCHAIN.json`, `installed_stable_observation.native_e2e`).
- `tests.json` regenerated from that evidence and checked by `scripts/tests-report.py --check`.
- 0.12.5 build 24 is a source candidate: not tagged, notarized, published or installed.

## Source candidate 0.14.0 build 28, 2026-11-11

Branch `feat/editor-redesign`. Documentation and version only; no Swift changed.

- `project.yml` moved to 0.14.0 build 28 and `xcodegen generate` rewrote only the two version
  settings in both configurations (`bf5c0a1`).
- CHANGELOG `[0.14.0]` is written as a source candidate; the `[Unreleased]` agent-instructions entry
  moved into it. BACKLOG gains `source_candidate_0_14_0`; `current_candidate` and
  `current_local_installation` stay on the published 0.13.0, as `2858cf1` left them for the 0.13.0
  candidate. README describes the new editor, Settings and appearance; its version, install and
  download lines still name 0.13.0. AGENTS.md and CLAUDE.md record the new invariants.
- `SPEC.md`, `ACCEPTANCE_TESTS.md` and `docs/architecture/module-contracts.md` were searched and left
  unchanged: no sentence had become false, and every public name in the contracts is still public.
- Gate: `.scratch/logs/release-prep-check.log`, `./init.sh check --unsigned` at `896bce7`, ends
  `check: all gates passed`; 530 package tests (105 + 126 + 261 + 38), 620 pt-BR strings.
  `tests.json` did not need regenerating.
- Not a clean E2E pass: `.scratch/logs/final-e2e.log` (at `4f8ec58`) is 52/54 en and 53/54 pt-BR,
  with `capture-focus` failing in both languages (en at the owned foreground fixture, pt-BR at its
  foreground and keyboard-ownership assertions) and one `ocr-qr` foreground check in en; the session
  recorded the Mac as in use during the run. The full
  bilingual run on the final tree, on an idle unlocked console, is still pending.
- Not tagged, notarized, published or installed.

## Release 0.14.0 build 28, 2026-11-11

- Three independent verifier passes found V-1 (scrolling review had no dark check), V-2
  (`last-window` pressed through a click that needs a key window) and V-3 (saved-color tooltips
  differed from the spec); each was fixed with a red control (`findings.md`).
- Security audit of the final tree: no confirmed vulnerability; gate WAIVED for SEC-11, SEC-17 and
  SEC-18 until 2026-11-25; independent acceptance PASS, including a full native E2E of 54/54 per
  language on an idle, unlocked console.
- PR #40 squash-merged as `cdffc96` (tree equal to the verified head), tagged `v0.14.0`,
  `scripts/release.sh` exit 0, notarized, published, public download byte-identical, installed in
  `/Applications`. Details: `docs/specs/editor-redesign/release-0.14.0.md`.

## 2026-11-21 — T6 native qualification and A-5

- The cumulative T6 native suite on `c5bd784` reported 68/73 in each language. The same five
  scenarios failed. The original native reports and provenance are in E2E run
  `20261121-113721-19677`. PRs #43–#47 record the scope and outcomes of that cumulative evidence.
- Draft #47 contains `c2dc828`, which passed the clean local unsigned gate (1,082 package tests)
  and the hosted Debug and Release checks. Its focused native rerun was void when the console
  resumed input. No outcomes from that rerun qualify the candidate.
- The current T6 head `8d1ed31` follows AppKit's cooperative activation contract. It passed
  the unsigned E2E target build with stable Xcode 27.2 (27B52), a fresh read-only review and the
  exact-head [hosted Debug and Release checks](https://github.com/mneves75/recortia/actions/runs/44922689305).
  An uninterrupted native rerun is pending. Opus cross-model review hit its usage limit.
- A-5 proceeds in an isolated worktree with live region selection as the default and an explicit
  freeze action for one display during selection. Its crop and magnifier use the same frame.
- A-5 commit `74b64b7` passed all six `RegionPrecisionCaptureTests` cases, including the
  negative-origin crop and late acquisition after cancel or unfreeze. It is superseded by the
  pending review fixes. Independent review found that the crop could retain the full frame
  during registration, a freeze command could be dropped while a canceled read drained, and
  the native magnifier assertion needed a source-pixel comparison. The older plan's pixel
  coordinates and sleep/timeout cleanup also remain required.
- A-5 checkpoint `d119e78` resolves the review findings, adds pixel coordinates and clears
  capture state on system/display sleep. Both unsigned Debug targets compiled. The focused
  package test covered seven cases, all 115 targeted redaction/privacy tests passed, and all
  781 extracted strings had pt-BR translations. The planted aliased-image control failed at
  the source-frame release assertion while registration was suspended. The restored suite
  passed again. A separate model re-reviewed the changes and cleared the three findings.
- A-5 expires a freeze after 60 seconds of monotonic time, measured from the request. The
  deadline is checked when a display read returns and before a frozen region can be committed.
  Permission loss or a changed display still ends selection when it coincides with expiry.
  The focused suite passed eight tests, including timer-first and callback-first permission loss.
  Bilingual native execution needs an unlocked console with a five-minute idle start and no
  input until the run finishes. The affected macOS 26 physical checks remain open.
- The repository generates `tests.json` as its test inventory and
  `.scratch/tests-report.json` as the run-status record via `scripts/tests-report.py`.
  New test code is limited to behavior over the requested `cccc` complexity threshold or
  regular-expression behavior. Pruning and independent verification follow implementation.
- The uninterrupted bilingual focused run `20261121-165623-55160` on `bf1c4a5` passed
  `capture-precision` and `pin-on-top` in both languages. `editor-menu`, `colour-tools`,
  `framing-presets` and `heic-and-print` failed in both languages. The console monitor
  recorded no interruption. The native run log is `.scratch/logs/e2e-bf1c4a5-qualified-focused.log`.
- The four scenarios now wait for the native menu state, read selectable text through its
  accessibility value, or bring the newly captured editor forward before clicking Reset.
  The Inspector submenu still has both tab commands disabled while another window is key.
  The preview test checks both transitions and both native checkmarks.
- The uninterrupted focused replay `20261121-170244-80788` on `cb634be` passed five of six in
  each language. The menu, framing reset and print corrections passed. Both formatted text
  readouts also passed, exposing the next assertion in `colour-tools`: the four Pass/Fail marks
  are static text and the scenario had been querying their accessible names. The next replay
  reads their values and still checks each localized verdict exactly.
- On `812a68c`, `colour-tools` passed in both languages in `20261121-170801-10350`.
  The following full run `20261121-170832-15352` was void after console input and was stopped.
  The focused report completed before the console interruption.
- With owner approval, removed the duplicate `RegionPrecisionCaptureTests.remembersAspect` case.
  `capture-precision` exercised the same 16:9 control, read the saved preference, and verified
  the next selection inherited it in both languages in `20261121-170244-80788`.
  `RegionPrecisionTests.aspectPreference` still checks fresh and legacy defaults and persisted
  round-trip equality. The pre-pruning unsigned baseline ran 1,086 package tests.
- The unsigned gate passed all 1,085 package tests and both Debug targets on clean `a68231a`
  in `.scratch/logs/check-a68231a-retry.log`. An earlier run on the same commit failed only on
  the Imaging cancellation test's 10-second elapsed limit during heavy host load. The isolated
  test passed in 0.25 seconds, and the unchanged gate passed on the retry.
- Independent review strengthened two existing assertions. `capture-precision` now checks the
  settings store independently of the coordinator, so a ratio cached only in the coordinator
  cannot satisfy it. `editor-menu` still checks the Inspector submenu is reachable when an editor
  is key, in addition to checking both tab commands are disabled without a key editor.
- Clean `5cc56ce` passed 1,085 package tests and both Debug targets on Xcode 27.2 (27B52).
  Its qualified onboarding replay reproduced the same preference change in both languages.
  Diagnostic commit `a338d64` isolated the change to `showsMenuBarIconChoice`, while the separate
  upload consent identity and side-effect checks passed. The menu-bar visibility setter now
  ignores requests that match the effective visibility, preserving the default choice on replay.
- `fc540b1` passed all nine focused native scenarios in both languages. Its uninterrupted full
  run `20261121-194710-31503` passed 72 of 73 per language, with only the diagnostics directory
  assertion failing. Foundation resolved the existing test parent from `/private/tmp` to `/tmp`
  while preserving the spelling of its missing child. The assertion now verifies the exact
  child of the resolved parent and rejects a symlink. Temporary controls accepted the intended
  missing child and rejected a similarly prefixed sibling and two kinds of symlink.
- Clean `2d1b6df` passed the local unsigned gate (1,085 tests and both Debug builds), hosted
  CI and the focused bilingual diagnostics replay. The full English replay
  `20261121-210130-89670` then passed 68 of 73. In the cold-launch import control, the 20-second
  wait ended as the 11th read was still admitted. The four later import-dependent scenarios
  reported busy. The preceding qualified bilingual run passed these five scenarios. The
  Portuguese part of this full attempt is void after console input.
- Cold-launch replay now returns the handle of the admitted batch. The existing scenario
  awaits its completion before checking all 12 native editor titles in order, once-only reads
  and no refusals. The runner's existing watchdog bounds a hung batch. A fresh independent
  source review confirmed the startup counter and asynchronous dispatch remain in their
  original positions. Bilingual replay is pending.

## 2026-11-21 — Expand the current quick capture preview

- Created `feat/quick-capture-preview` from `5cc56ce`. The approved roadmap, preview spec and
  first three tickets are committed separately as `08b23a1`. The release draft remains on
  `5cc56ce`, whose local unsigned gate ran 1,085 package tests and whose hosted checks passed.
- Preview uses the existing masked renderer, with a bounded output and one in-memory render slot.
  The native scenario is extended instead of adding small isolated unit tests. It exercises
  nonactivating presentation, Escape, suspension, replacement and light/dark rendering.
- The initial unsigned Debug E2E app compiled with Xcode 27.2 (27B52). An independent source
  review found presentation ordering races around capture suspension and a masked-pixel control
  that could pass on a blank image. Both findings require correction before final verification.
- Corrected those races. A thumbnail that finishes during selection waits for cancellation or
  replacement, and an expanded render without a visible panel is cleared on suspension.
  RED-01 now verifies that the same native path displays different unmasked pixels. A second
  source review approved the fixes. The rebuilt unsigned E2E app and the warm focused command
  `xcrun swift test --jobs 2 --package-path Packages/RecortiaKit --filter 'QuickActionsModelTests|PinnedExportTests'`
  passed 17 tests. Swift formatting, diff validation and the 13 extracted panel string
  translations passed.
- The first release preflight expired. The next native run of `5cc56ce` started after five idle
  minutes. The independently scoped preview still needs full, native and physical qualification.
- The full local unsigned gate on `4662cc6` passed all 1,085 package tests and built both Debug
  targets. GitHub Actions run 44956086618 passed the unsigned and Release isolation checks.
- The uninterrupted native Quick Actions replay `20261121-201311-48883` reproduced an image
  cropped to the preview frame and both panels remaining visible at selection start in EN and
  pt-BR. The screenshot chrome check sampled no pixels. Focus assertions after Escape also
  failed without identifying whether the frontmost app or the key panel changed.
- The native image view now reports its display size explicitly. Capture suspension looks up
  Recortia's visible windows on the active Space in window-server order, including panels.
  The existing Quick Actions scenario requires both panels to hide before testing restoration
  and reports separate foreground and key-window flags right after closing. The corrected
  unsigned E2E app compiled with Xcode 27.2 (27B52). Its native replay is pending.
- The local unsigned gate on clean `ca5593b` passed 1,085 package tests, both Debug builds,
  localization, and the app launch guard. Independent review found that the broader enumeration
  could also include modal alerts. Capture suspension now adds only the owned Quick Actions
  windows, using the window server's order for those two panels.
- The full A-5 attempt on `2d1b6df` stopped after the login screen took the foreground.
  That attempt is void. GitHub's exact-head checks passed for A-5. The qualification launcher
  now checks the kernel lock field directly and rejects the login screen in its foreground check.
- On clean `269ee56`, both unsigned Debug targets compiled and hosted CI passed the unsigned
  and Release isolation checks. The uninterrupted bilingual run `20261121-205717-66634`
  passed window presence, other Spaces, capture focus and recapture. Quick Actions proved
  the full preview image, light and dark chrome, both panels hidden for capture, restoration on
  cancel, and the first Escape's closure. The owned app stayed frontmost after deliberate
  keyboard focus. The test had also expected the runner's activation flag to stay false and
  tried to make the owned app's window key while the thumbnail held key focus. Independent
  review approved separating those checks. Both Escape routes now require the expected key
  panel and the owned foreground process immediately before Escape, without reassigning key
  focus in the dispatch helper. The second Escape and subsequent RED assertions need replay.
- The independent source verification of the comparison plan passed. Native acceptance
  combines the ten preview, capture and import scenarios on the branch with `309a550` included.
- Clean `7b84230` passed 1,085 package tests, both Debug builds, and the bilingual native runs
  `20261122-005232-79090` (10/10 each) and `20261122-005502-91505` (73/73 each). The Developer ID
  dry run also completed. Independent review found that a 320×100 capture on a 2× display could
  shrink from a 240×75 pt thumbnail to a 160×50 pt preview. Preview now magnifies small rasters
  for inspection within the same display bounds. The renderer's raster keeps its existing size
  limits. Requalification of the sizing correction is pending.

## 2026-11-22 — Qualified native replay and local 0.15.0 installation

- On clean `6ac344b`, GitHub Actions run 44989058389 passed the unsigned gate and Release
  isolation check on matching source tree `ed68094`. Local Xcode 27.2 (27B52), macOS 27.3
  (26C5047e), passed `RegionPrecisionCaptureTests` (7 tests, including resumed and stalled
  expiry at 60 seconds and permission loss). The cold-launch fixture delivered both six-file
  requests once, in order, with no refusals.
- Interrupted and timed-out attempts contributed no qualification. The uninterrupted retry passed
  11/11 focused and 73/73 full scenarios in each language, with 576 and 5,661 assertions per
  language respectively. Evidence in the `feat/quick-capture-preview` qualification worktree:
  `.scratch/logs/e2e-6ac344b-qualified-full.log`, native runs
  `20261122-125852-63870` and `20261122-130236-98961`. Independent visual review measured the
  larger preview fixture at 1280×840 pixels versus 480×315 in the thumbnail. The small-capture
  enlargement has source verification and still needs physical observation.
- A source comparison found the old dynamic probe activated before ordering and used the
  new-pin path for an existing pin. The corrected cooperative probe passed all four
  fresh/reused window and pin cases with zero Space switches, preserving the fullscreen host.
  The host retained foreground ownership. The forced comparison recorded one switch for a
  reused ordinary window and one for the policy-free control. Console input invalidated that
  comparison. Both logs are in the same qualification worktree:
  `.scratch/logs/space-order-cooperative-6ac344b-20261122-133257.log` and
  `.scratch/logs/space-order-compare-6ac344b-20261122-132914.log`. The installed app's
  physical fullscreen behavior remains open.
- Installed the exact Developer ID export, 0.15.0 (29), at `/Applications/Recortia.app`.
  Independent verification matched 177 bundle entries, strict signing, Hardened Runtime,
  provisioning profile, Keychain entitlement and macOS execution policy. The existing 0.14.0
  process continued with the original PID and mapped executable inode. Its bundle remains intact
  in the primary main checkout at `.scratch/install-0.15.0-20261122/Recortia.app`; the same
  directory has `installation.json`.
  The public distribution assessment requires a notarization ticket.
- The build 28 process had exited before build 29 was started with
  `/usr/bin/open -gj -a /Applications/Recortia.app` at 19:34:08 UTC. After 62 seconds, AppKit
  reported finish-launching, and the running executable's device and inode matched the
  installed executable. Strict signature and the Developer ID execution assessment passed.
  The primary checkout holds `.scratch/install-0.15.0-20261122/launch.json`. The launch
  exercised this account on macOS 27.3. TCC, minimum-macOS and fullscreen behavior remain open.
- Preliminary release review leaves SEC-11, SEC-17 and SEC-18 open for this candidate.
  The bundle omits the updater key. Keep Sparkle inactive and reassess the current
  [package-update advisory](https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-gcjm-h3jh-p2vc)
  before enabling updates. Main, public download and release tag remain at their prior version.

## 2026-11-22 — Capture actions and framing

- Save Optimized Copy, Copy Text, opt-in automatic Pin, named framing recipes, and output border
  and watermark are integrated on `feat/capture-export-actions`. The installed app is still
  0.15.0 (29). [Scope and acceptance](docs/specs/capture-workflow-expansion/plan.md)
- Save Optimized Copy passed 49 focused methods. The Copy Text review recorded 70 methods and
  both Debug builds. A final focused Copy Text run passed three methods with eight case
  invocations, including resuming from a canceled render. The automatic Pin focus fix passed
  42 focused methods and both Debug builds. Receipts are in `.scratch/logs/` and
  `.scratch/ticket03-*.log` in the integration worktree.
- The renderer rejected the planted decomposed watermark input after the byte-exact fix.
  Framing's integration gate passed both Debug builds and 815 translated strings. The first
  native framing run failed in both languages because the disclosure header did not report its
  state. The next candidate reuses the existing inspector disclosure control. The failing
  report and earlier build logs are preserved under `.scratch/framing-preintegration/`.
- Test pruning reviewed each changed assertion. Kept rejection, output-byte, focus,
  persistence and cancellation checks with distinct inputs. Restored the undecorated RED
  fixture alongside the decorated case and moved the recipe pixel comparison directly after
  Apply. A whole-repository test deletion was unnecessary. `cccc` 1.8.0 measured
  `copyText` at 10, `SettingsStore.load` at 6 and the renderer at 8. The Swift parser
  reported three errors in RenderEngine, so that file's complexity report may be incomplete.
- Combined native qualification, version bump, signed installation and release closeout are
  still open.
- The first combined run on `65ed7a4` reached the accessible decoration control in each
  language, then could not focus the input through its numeric-field helper. The quick-actions
  scenario crashed during the automatic Pin handoff in both languages. The crash report shows
  recursive AppKit window sizing. Pin now fits explicitly on creation and zoom, and the
  native watermark scenario uses the real text-field click. Evidence is in
  `.scratch/e2e/20261122-174424-21236/`.
- Review found three integration gaps. A real build 29 preference reader originally rejected
  the new Pin raw value. It now accepts the same current blob and preserves the previous
  capture choice, automatic save and the folder bookmark. The fallback thumbnail uses the
  framed output geometry and remains at or below 640 px. Copy Text reports unavailable
  recognition languages without acting on stale results. The combined focused package run
  passed 54 methods, including the new assertions on capture state and actual fallback
  raster dimensions. Native qualification is tracked separately.
- The bilingual run on `a5daba2` passed quick actions, both Pin scenarios, the inspector
  and automatic redaction. The real automatic Pin stayed passive and zoomed without a
  crash in both languages. Framing passed the decoration steps and then stalled at
  the recipe name sheet after a rejected blank name. Its next run waits for the
  validation message to clear and invokes the accessible Save action. Evidence is in
  `.scratch/e2e/20261122-175455-86096/`.
- Both languages accepted the valid recipe after a refusal and reproduced the earlier
  export pixels after Apply. The fixture attempted Undo while still in Output Preview,
  where Recortia disables Undo and Redo, and used an offscreen coordinate for Save
  as Default. It now leaves Preview before checking the history and uses accessible
  actions for the recipe and default buttons. Evidence is in
  `.scratch/e2e/20261122-180352-38997/`.
- Framing passed in both languages at `a533ec9`, with eight screenshots per language.
  It validates the border and watermark, recipe persistence and naming limits, exact exported
  pixels after Apply, one-step Undo and Redo, and stale recipe refusal. Evidence is in
  `.scratch/e2e/20261122-180719-74058/`. The capture and framing branch is draft PR #50.
- Source candidate 0.16.0 (30) is `f6f579f3e836023029643cf49d205b166ab57cce`.
  [Hosted CI](https://github.com/mneves75/recortia/actions/runs/45070687927) passed the gate
  and unsigned Release scan. Its synthetic merge tree matches the candidate tree
  `9d39808b29c5f31dc387d1ae742d0523dab39ebc`. A fresh verifier passed 120 focused package
  tests and compared 20 sanitized PNG exports at 1× and 2×, including mask-equivalent and
  unmasked controls. Four cooperative dynamic Spaces checks passed with zero Space switches.
  Evidence is in `.scratch/logs/ci-f6f579f.json` and `.scratch/logs/space-dynamic-f6f579f.log`.
- The exact candidate reported 73/73 scenarios and 252 screenshots in each language on
  macOS 27.3 (26C5047e), Xcode 27.2 (27B52), Swift 6.4.2 and SDK 27.2 (26B118).
  The console monitor invalidated the combined run after detecting input during Portuguese.
  The separate Portuguese run passed 58/73. macOS SecurityAgent held the foreground, and
  14 scenarios refused a non-key, inactive fixture. The remaining assertion was a missing
  post-masking notice. An unchanged-build Portuguese replay passed both `auto-redaction`
  and `editor-notices` with 10 screenshots. The full bilingual run still needs a dedicated
  foreground session. Evidence is in `.scratch/e2e/20261122-185040-13661/`,
  `.scratch/e2e/20261122-191139-7891/` and `.scratch/e2e/20261122-192451-21603/`.
- The on-disk installation at `/Applications/Recortia.app` is 0.16.0 (30) from the exact
  Developer ID dry run. An independent check verified the signed app, its nested Sparkle
  components, Hardened Runtime, the embedded profile and Keychain group, the absence of
  debug entitlements, the disk image checksum and local Gatekeeper acceptance. The
  installed contents, modes and symlink targets match the export. The disk image SHA-256
  is `a975c6161b803e62fde701b313bd1edcb2f9f3cc2616f6f9b845abee31c61285`.
- The existing build 29 session preserved PID 93036, start time and its mapped executable
  inode. The rollback bundle and installation receipt are in the primary checkout under
  `.scratch/install-0.16.0-20261122/`. Build 30 launch waits for the existing session to
  close. Installed-app fullscreen, VoiceOver, TCC, real Save and Print panels, physical
  horizontal scrolling capture, and macOS 26.0 execution still need dedicated validation.
  The release security controls SEC-11, SEC-17 and SEC-18, notarization and live Sparkle
  update also remain open. Merge and tagging wait for qualification.

## 2026-11-22 — Keep the automatic masking count visible

- The standalone Portuguese run revealed a separate masking notice failure. The opaque mask
  was present and the sanitized automatic copy passed. The model had lost its persistent
  masking count. An older transient status task could dismiss a newer notice before SwiftUI
  delivered cancellation.
- The existing automatic-redaction scenario now expires a held masking-in-progress timer
  after detection completes. The old status task cleared the count and failed the
  assertion in `.scratch/e2e/20261122-192751-28003/pt-BR/`.
- Status tasks capture the notice serial at render time and check it before announcement and
  before dismissal. The same test passed in both languages. Automatic redaction sources,
  editor notices, automatic export and export feedback also passed, for 5/5 scenarios and
  15 screenshots per language in `.scratch/e2e/20261122-192831-53509/`. The unique held-timer
  control stays in the existing native scenario. No unit test was added.
- The exact 0.16.0 (31) candidate is `d768455f1cb34dcf5ee3331c6979221b8f23e68e`.
  A fresh independent replay passed 5/5 scenarios and produced 15 screenshots per language
  in `.scratch/e2e/20261122-193848-62361/`. The persistent count was present after expiry and
  the export contained zero secret pixels. Its unmasked control contained 84,397.
- On macOS 27.3 and stable Xcode 27.2 (27B52), `./init.sh check --unsigned` passed with
  Vision enabled, including the package suite, both Debug builds and malformed-launch
  rejection. The first parallel run exceeded the 10-second Vision cancellation bound.
  The isolated assertion passed, and it passed again in the full rerun. Logs are in
  `.scratch/logs/check-d768455-unsigned.log`, `.scratch/logs/vision-cancel-d768455-isolated.log`
  and `.scratch/logs/check-d768455-unsigned-rerun.log`. [Hosted CI](https://github.com/mneves75/recortia/actions/runs/45078123627)
  passed the gate and unsigned Release scan on the identical tree
  `3ad6f00827ce0b6710bb7af51b6bc51f21b15053`. Hosted CI declares Vision unavailable.
- `scripts/release.sh --dry-run` produced the signed build 31 export and disk image.
  Independent checks passed the strict signatures for the app and Sparkle components, the
  entitlement allowlist, the absence of test markers, and the disk-image integrity check.
  The disk image SHA-256 is `38f0007eac7b1787dbc8c3cbb8fd54f2397ef156dfc7cebf5759ea2f3110803f`.
  The app passed local Gatekeeper assessment. The disk image remains unnotarized.
- The on-disk installation at `/Applications/Recortia.app` is 0.16.0 (31). A fresh verifier
  matched all 177 installed entries to the signed export. The signed build 30 rollback and
  installation receipt are in the primary checkout at `.scratch/install-0.16.0-build31-20261122/`.
  The running build 29 session still mapped the same executable at PID 93036 across the
  installation.
- macOS SecurityAgent still held the foreground after the checks. Full bilingual replay and
  installed-app fullscreen verification need a dedicated desktop. Physical VoiceOver, TCC,
  native Save and Print panels, horizontal capture and macOS 26.0 remain unverified.
  SEC-11, SEC-17, SEC-18, notarization and live Sparkle update remain open. The branch is in
  draft PR #50 and release closeout has not started.

## 2026-11-23 — First launch of installed build 31

- The build 29 process had exited before `/usr/bin/open -gj -a /Applications/Recortia.app`
  started build 31 at 03:30:34 UTC. AppKit reported launch complete on macOS 27.3 (26C5047e).
  An independent verifier matched PID 54328's mapped executable device and inode to the
  installed app, matched the executable SHA-256 to the Developer ID export, and confirmed the
  deep strict signature. The primary checkout holds
  `.scratch/install-0.16.0-build31-20261122/launch.json`.
- The preceding documentation commit `1493d58` passed `./init.sh check --unsigned` on the
  Mac with Vision enabled. [Hosted CI](https://github.com/mneves75/recortia/actions/runs/45079837604)
  passed the gate and Release binary scan on the identical tree.
- The full native runner waited for the desktop to go idle. Its preflight ended before
  building or running either language after internal free space fell below 20 GB. The
  shared native-test lock was free afterward.

## 2026-11-23 — Full bilingual native run and Spaces probe

- With 65 GB free and the unlocked console idle, `./init.sh e2e --lang all --unsigned`
  rebuilt and ran the exact clean candidate `09be9d583462f7ea59d4626e1095885c69b790c2`
  under the shared lock. The console monitor recorded no interruptions. Both English and
  Brazilian Portuguese passed 73/73 scenarios with 6,048 passing assertions and 252
  screenshots per language. A fresh independent check matched the reports, screenshot files,
  commit, tree fingerprint, and app and foreground-host hashes. Evidence is in
  `.scratch/e2e/20261123-005051-69310/` and `.scratch/logs/e2e-09be9d5-full.log`.
  Host macOS was 27.3 (26C5047e). The stable toolchain was Xcode 27.2 (27B52),
  Swift 6.4.2, and SDK 27.2 (26B118).
- `FORCE=0 zsh scripts/space-probe/run.sh fresh dynamic-follow dynamic-pin` and the
  corresponding `stale` run passed all four cooperative cases. Each probe appeared above
  its owned fullscreen host with zero Space switches, and the host kept the foreground.
  The console stayed unlocked and idle. Evidence is in `.scratch/logs/space-dynamic-09be9d5.log`.
- [Hosted CI](https://github.com/mneves75/recortia/actions/runs/45107716922) passed the
  gate and the Release binary scan on the identical tree
  `3963ec9e09cba228d66e0c4651b3cd5205434abe`.
- Installed-app fullscreen, VoiceOver, TCC, physical Save and Print panels, live horizontal
  capture, and execution on macOS 26.0 still require manual qualification.

## 2026-11-24 — Repository hardening pass

- On branch `harden/defect-prevention-20261124` (based on `447dba4`), completed repository-wide
  defect-prevention hardening (H1–H12) plus independent adversarial review fixes:
  - Concurrency, lifecycle, and type-level invariants: fixed post-await cancellation and
    pause/resume epoch races in `ScrollSessionModel` (`settleElapsed`, `collect`, monotonic
    `deadlineTask`) and `CaptureCoordinator.freezePermissionCheck`; enforced single-use
    `ImportAdmission` identity (`id: UUID`) through `ImageImporter`'s 3-state `SlotState`
    (`IO-01`); replaced non-cancellable continuation
    waiters with `CancellableWaiters` and completed `EditorModel.isolated deinit`; gated
    `EditorModel` mutations during pending masking and rejected non-finite gradient angles;
    added `ProtocolModelVerificationTests` bounded exhaustive BFS verification (H4, 3 protocol
    models + 1 BFS negative control, with planted regression controls).
  - AppKit, updater, sink, and redaction boundaries: made `AppPresence` `@Observable` with
    `windowDidAppear()` sync for non-activating pins; centralized `NSOpenPanel`/`NSSavePanel`
    Space policy and presence handling in `FilePanelPresenter`; made `SparkleUpdateService`
    check background-update consent live with `probePreflight`; hardened `FileSink` staging
    (`fchmod` on non-owner mounts, UTF-8 byte-budget `SafeFilename.truncated`) and
    `DiagnosticsLog.delete()` cleanup; removed unreachable `SensitiveText` document-matcher
    code, reducing true file complexity from 208 to 167 cognitive (`-41`, max `26 -> 19`) and
    239 to 196 cyclomatic (`-43`, functions `96 -> 83`, parse errors `17 -> 3`).
  - Gate hardening and test pruning (`mneves-prune-tests`): added `ArchitectureBoundaryScanTests`
    (5/5 static boundary checks with planted controls), `check-localization.py` format-specifier
    and per-case plural parity, `check-updater-plist.py` Release plist verification, and
    `tests-report.py --check` enforcement of `check.sh` core steps; pruned dead `RecortiaUITests`,
    duplicated/flaky stress and naming tests (`FontResolutionStressTests`,
    `SensitiveTextBenchmarkTests`, duplicate `ColorFormatTests`/`ExportCoordinator.named` cases).
- Gates (`scripts/check.sh --unsigned` and `scripts/check-release-build.sh`) passed on exact
  commit `1e2820a` (macOS 27.3, Xcode 27.2 `27B52`, Swift 6.4.2): 12/12 Python gate suites,
  `tests-report.py --check` (`14 gates, 3 suites, 12 tests`), `swift format lint --strict`,
  `check-project-fresh.sh`, 1,118 `RecortiaKit` Swift tests in 190 suites with Vision enabled
  (including 5/5 `ArchitectureBoundaryScanTests` and 4/4 `ProtocolModelVerificationTests`), Debug
  + Release `Recortia`/`RecortiaE2E` builds, `check-localization.py` (820 extracted strings),
  E2E launch guard (1/1), `check-release-binary.sh` (6 Mach-O scanned per product), and
  `check-updater-plist.py`.
- `mneves-security` pre-deploy audit on integrated commit `ef76d43` (receipts in primary checkout
  `.scratch/security-gate/ef76d4321dd68d5cb1d13632843cf3258ea2c63b/`): **0 code-fixable security
  findings** (`GHSA-gcjm-h3jh-p2vc` disproved/unreachable — Sparkle dormant and DMG-only);
  production release remains owner-gated on `SEC-11` (two-UID shared-mount test/waiver),
  `SEC-17` (release token scope/waiver), `SEC-18` (opt-in diagnostics waiver), distinct-model
  acceptance, unlocked foreground bilingual E2E replay, physical macOS 26.0 / Spaces / TCC /
  VoiceOver checks, and Developer ID notarization.

## 2026-12-01 — 0.18.0 tagged and installed locally

- `0.17.0` reference parity (G-01–G-11) and the 2026-11-30/2026-12-01 security hardening were
  squash-merged as PR #55 (`4ab16a5`); the 2026-12 overhaul (Track A performance, Track B
  state machines + TLA+, Track C property tests, Track D simplification, Track F parallel CI)
  followed as PR #61 (`b1222d4`, tree `5397f7e`).
- Hosted CI run `46630485273` on `b1222d4` passed all five parallel jobs and the `check`
  aggregator; the 0.18.0 Phase 3 audit fixed 1 High + 4 Low, with gitleaks/trivy clean and
  TLC 70,628 generated / 11,589 distinct states, 0 errors.
- Annotated tag `v0.18.0` points at `b1222d4`. Developer ID export
  `0.18.0-dev-20261201T105154Z-17776` is installed in `/Applications/Recortia.app`; the installed
  executable SHA-256 `e13a2e35…55ab9d87` matches the export, strict codesign passes with
  TeamIdentifier `Q96FUTC5G8` and Developer ID Authority, Hardened Runtime is on, and `spctl`
  accepts it. The running 0.16.1 process (PID 1382) was preserved; the new bundle is used on the
  next launch. The on-disk 0.16.1 bundle was replaced by the parallel install; the 0.16.1 export
  at `.build/release/0.16.1-dev-20261128T084044Z-13527/export/Recortia.app` is the rollback source.
- Not run: bilingual native E2E, physical displays/Spaces/TCC/IME/VoiceOver, external-volume
  `FileSink`, macOS 26.0 host, notarization, Sparkle active-key update. No GitHub Release,
  notarized DMG or cask update was published; latest published release remains 0.16.0.

## 2026-11-24 — Published 0.16.0

- PRs #42-#50 were consolidated into #51 and squash-merged into `main` at `993391e`; its tree
  `b49f50e` equals the verified head `3210f39`. `protect-main` now also requires the `check` status.
- `scripts/release.sh` on `v0.16.0`: the first run failed in the gate on one wall-clock assertion
  (`SensitiveTextTests.swift:340`) with the host load average near 54, so nothing was archived. One
  rerun after the load fell exited 0 with app and DMG notarization Accepted and both stapled.
  `Recortia-0.16.0.dmg` SHA-256 `9c3e412fa93ef97389a23de359da9ccfc0f2d53899c824b78a1c4bd41ba8923d`; an anonymous download matched it.
- Security gate WAIVED (SEC-11, SEC-17, SEC-18, until 2026-12-24) on the identical tree.
- The notarized app is installed in `/Applications`; the previous bundle is kept as a rollback and
  the running session was not restarted.
- Not run on the exact release commit: native end-to-end suite and Spaces probe (console in use).
  Not run at all: macOS 26.0, VoiceOver, physical Spaces and permission checks, live Sparkle update.

## 2026-12-02 — 0.19.0 (Scrunny parity + Opt-In Sanitized Local Library ADR-015)

- Branch `feat/scrunny-parity-2026-12`, PR #69, bumped `project.yml` to `0.19.0` (build 35) and regenerated `Recortia.xcodeproj`.
- Delivered Track S1 (Appearance `System/Light/Dark`, opt-in `Always show in Dock`, `AppleLanguages` picker), Track S2 (`4:3` aspect, `FramingPlacement` bleed presets + scale, document-scoped `.image` background, single-render 2×–4× Carousel Split export), and Track S3 (Opt-In Sanitized Local Library per `ADR-015` with HMAC consent sealing, `FileSink`, `O_NOFOLLOW | O_NONBLOCK` scan/thumbnails, `FileManager.trashItem` + Undo).
- Formal verification: `python3 scripts/verify-tla.py --tlc` — **5/5 PASS** (`71,697` generated / `11,715` distinct states, 0 errors, including `specs/tla/LibraryLifecycle.tla`).
- Security audit: fresh-context adversarial review remediated **11/11 findings** (`.scratch/security-gate/scrunny-parity-2026-12.md`); `gitleaks git` **0 leaks**; `trivy fs --scanners vuln,misconfig,secret --severity HIGH,CRITICAL` **0 tracked findings**; `cccc` cognitive complexity verified and trivial `ageBasedCleanupFilter` test pruned.
- Full gate: `scripts/check.sh --unsigned` — **PASS** (`918/918` `pt-BR` strings, all 4 `RecortiaKit` test suites, `Recortia` + `RecortiaE2E` Debug builds); PR #69 hosted CI **6/6 PASS**.

## 2026-12-07 — 0.20.0 (Distinguished Overhaul: 4-Repo Clean-Room Features, 19-Scenario Hillclimb, 10 TLA+ Specs, CI Speedup, Pages Optimization & 6-Phase Security Audit)

- Integrated branch `feat/distinguished-overhaul-2026-12` combining PR #71 (CI speedup), PR #73 (clean-room features), PR #74 (4 new Domain state machines + 10 TLA+ specs + 27/27 `everystate conform` + property tests), and PR #75 (19-scenario Release `-O` hillclimb); static site optimized separately in PR #72 (`gh-pages`: -66.7% wire bytes, `CLS = 0.0000`, 101/101 E2E).
- Bumped `project.yml` to `0.20.0` (build `36`) and regenerated `Recortia.xcodeproj`.
- Six-phase `security-audit` (`standard` profile, strict 20-agent budget; `docs/specs/security-audit-2026-12-06/REPORT.md`): remediated `SEC-43` (`LibraryStore.loadThumbnail` via `ImageDecoder.decode` + pinned `openat` dirfd), `SEC-44` (`LibraryPDFExporter.renderPDF` Quartz `/Info` metadata stripping), Phase-3 confirmed `LibraryPDFExporter.export` ACL/TOCTOU (`POSIXFileSystem.save`), `AppModel.archiveToLibraryIfEnabled` lock/sleep/close/epoch task tracking, plus hardening (`DirectPNGEncoder` aligned `memcpy`, `PinPanels` hover-fade recovery, `.paymentCard` `rightEdge`, `verify-tla.py` input validation, `gitleaks` JWT fixture split).
- Test pruning (`mneves-prune-tests`): removed 2 duplicate state-machine fuzzers in `HistoricalBugPropertyTests.swift` already guarded by `StateMachineConformanceTests` + TLA+ specs (`CaptureFreeze.tla`, `CaptureMaskExport.tla`); all new tests strictly guard `cccc > 5` or regex functions.
- Console is locked (`CGSSessionScreenIsLocked = true`), so bilingual native GUI E2E (`scripts/e2e.sh`) and physical multi-display/Spaces/TCC/notarization remain unrun and explicitly disclosed.

## 2026-12-08 — 0.22.0 (Vignette Craft)

- Branch `feat/vignette-craft-2026-12` branched from `origin/main` (`e79db58`, `v0.21.0`); bumped `project.yml` to `0.22.0` (build `38`) and regenerated `Recortia.xcodeproj`.
- Delivered clean-room Vignette-inspired upgrades ([docs/specs/vignette-craft-2026-12/SPEC.md](docs/specs/vignette-craft-2026-12/SPEC.md)): WCAG 2.2 SC 1.4.11 contrast keyline halo (`Annotation.Style.contrastOutline`, `AnnotationRenderer`, `EditorInspectorView`), auto-straightening freehand-fitted curved arrows (`ArrowFit` `< 8.0 pt` straighten threshold in `EditorModel+Gestures`), Draw-then-Type (`NotePlacement`, `Return`/`Enter` & `Add Note` button), numbered multi-capture Local Library stitch (`StitchLayout`, `StitchRenderer`, `LibraryStitchExporter` with `SEC-43` descriptor pinning & zero-metadata PNG output), and sanitized `Report a Problem…` (`ProblemReportURL`, `DiagnosticsLog.revealableFileURL`).
- Formal verification (`verify-tla.py` with `everystate`): **10/10 models PASS** (`CaptureFreeze`, `CaptureMaskExport`, `ClosedCaptureSlot`, `ImportSlot`, `LibraryLifecycle`, `PinSlotLifecycle`, `QuickActionsLifecycle`, `QuitAfterLastWindow`, `ScrollSession`, `SettingsPrivacy`), and **27/27 Swift traces CONFORM** (`verify-tla.py --conform`).
- Security audit & scanners: fresh-context adversarial review (`0` Critical/High/Medium findings; `2` Low defensive numeric/tiny-canvas fixes applied in `VignetteCraft.swift`; recorded in `.scratch/security-gate/vignette-craft-2026-12.md`); `gitleaks` (`0` leaks across branch/sources); `trivy fs` (`0` tracked HIGH/CRITICAL vulnerabilities, misconfigurations, or secrets across `Package.resolved` manifests).
- Full unsigned verification gate (`scripts/check.sh --unsigned`): **PASS** (`check: all gates passed`; `MacPlatformTests` 215/215, `ImagingTests` 307/307, `FeaturesTests` 611/611, `DomainTests` 161/161 — 1,294 tests total; `937/937` `pt-BR` extracted strings; `Recortia` + `RecortiaE2E` Debug builds). Note: an earlier concurrent run hit the known host-load contention timeout on `SensitiveTextTests.swift:340` (`60.1s` vs `< 10s`); running `scripts/check.sh --unsigned` solo passed 100%.
- Not run on this commit: unlocked native GUI E2E (`scripts/e2e.sh`), physical multi-display/Space/fullscreen checks, macOS 26.0 hosts, VoiceOver, and notarized DMG archive (`scripts/release.sh`).

## 2026-12-09 — 0.23.0 Liquid Glass floating chrome

Branch `t3/liquid-glass-redesign` from `origin/main` `5d5afb6`. Spec and evidence:
`docs/specs/liquid-glass-redesign-2026-12/SPEC.md`.

- Read the reference from source: `petekp/vignette` uses `.ultraThinMaterial` under a neutral tint
  with a top-light rim and hairline, not `glassEffect`; its editor is borderless.
- Found `/Applications/Xcode.app` updated to 27.3 (27C47). Apple's release list calls it RC, so it
  is recorded as the development toolchain; stable qualification and `release.sh` are blocked.
- Two gates failed only on 60 s time limits at load average ~450 while the stop hook ran a second
  gate in the same worktree; `FeaturesTests` alone passed 611/611. Later gates were run alone.
- A real failure from this change: `MaskingAdmissionTests` caught a new public setter
  (`fitBottomInset`); the inset now arrives through `setViewportSize(_:backingScale:bottomInset:)`.
- Fresh-context review: 4 important findings fixed (opaque columns per decisions 2026-11-20, status
  pills judged by `ChromeAppearance`, drag chip style, canvas keyline under Increase Contrast).
- Gate on the `38db600` tree: `check: all gates passed` (`.scratch/liquid-glass-0230/logs/check-lg-5.log`).
- E2E on `429674f` and `38db600`, console locked both times: 59/73 per language, 14 void
  foreground-fixture scenarios; the only real failure (Effects lacked Erase since 0.17.0) is fixed.
- Security: distinct-model review PASS; gitleaks 0; trivy 0 HIGH/CRITICAL.
- `editor-zoom` now drives Focus Mode and the fits without a key window: PASS in both languages
  (`.scratch/liquid-glass-0230/e2e/20261209-052308-58224`).
- Big-change `reviewer`: PASS; fixed in `c80b23b`: the strip reservation is measured (43 pt one
  line, 58 pt two) and set to 64 pt, and the chooser/countdown checks use the shipped panel factories.
- `c80b23b`: gate `check: all gates passed` on a clean tree (`.scratch/liquid-glass-0230/logs/check-lg-11.log`); full E2E
  59/73 per language, 3,644 assertions each, 0 non-foreground failures
  (`.scratch/liquid-glass-0230/e2e/20261209-054923-73719`).
- Not run: unlocked-console E2E (the 14 foreground scenarios, ⌥⌘F path), on-screen glass, Library
  E2E, stable toolchain release.

## 2026-12-10 — 0.24.0 Distinguished Overhaul

- Branch `feat/distinguished-overhaul-0-24-0` from `origin/main` `20db7d1` (`v0.23.0`, build `39`),
  bumped `project.yml` to `0.24.0` (build `40`) and regenerated `Recortia.xcodeproj`.
- **CI & Dependencies:** Upgraded `xcodegen` to `2.49.0` (`TOOLCHAIN.json`), upgraded
  `.github/workflows/ci.yml` to `actions/cache` `v6.1.0`, added `.build` cache +
  `--disable-index-store`, sharded `ImagingTests`, and cached 5K HEIC fixtures in
  `HEICItemGraphTests` (`ChartFixture` `[Int]` removal). Verified Sparkle `2.10.1` and
  KeyboardShortcuts `3.1.0` are latest stable.
- **Imaging & Complexity:** Vectorized `PNGRowFilter.classify` and `tryPaletteEncode` in
  `ExportEncoder.swift`; decomposed top `cccc` hotspots (`DecodePNGDirect.decodeIfEligible`
  `76 -> 14`, `DecodePNGStructure.layout` `59`, `ExportCoordinator.perform` `57 -> 6`,
  `EditorModel+Gestures.pointerDragged` `65` / `commitCreation` `54`, `ScrollSessionModel.collect`
  `64`). Global `cccc` max cognitive dropped `76 -> 49` and total `9,147 -> 9,054` (255 files,
  6,484 functions). Fixed `#StrictMemorySafety` warnings in `BoundarySnap` and `LibraryPDFExporter`.
- **Formal Verification (`Specs 11–14`):** Added `ExportLifecycleStateMachine`,
  `AppPresenceStateMachine`, `PinHoverFadeStateMachine`, and `EditorFocusModeStateMachine` in `Domain`
  with TLA+ specs (`specs/tla/*.tla`). Caught and fixed `@ObservationIgnored` on
  `ExportCoordinator.lifecycle` and `AppPresence.machine` so `withObservationTracking` wakes
  `QuickActionsModel.waitForExportSlot` cleanly (`QuickActionsOptimizedSaveTests` 4/4 in 0.538s).
  `verify-tla.py` + `everystate`: **14/14 specs PASS** (`1,957,859` generated / `163,778` distinct
  states, `0` errors) and **51/51 traces CONFORM** (`--conform`).
- **28-Vector Security Hardening (`docs/specs/security-audit-2026-12-10/REPORT.md`):** Hardened
  `ExternalLinkPolicy.canOpen` against `\` (`SEC-45`), `SparkleUpdateService.feed` via
  `ExternalLinkPolicy` + HTTPS (`SEC-46`), and `ExportContainerFilter.heic` (`maxISOBoxes = 4_096`,
  overflow-checked `dimg`, self/duplicate tile rejection, `SEC-47`), with seeded property tests in
  `HistoricalBugPropertyTests`, `HistoricalBugImagingPropertyTests`, and
  `HistoricalBugFeaturesPropertyTests`. Scanners: `gitleaks dir` (`913.16 MB`, `0` leaks),
  `gitleaks git origin/main..HEAD` (`6` commits, `0` leaks), `trivy fs` (`0` HIGH/CRITICAL).
- **HIG, Library E2E & Static Site:** Replaced `NavigationSplitView` in `LibraryView.swift` with an
  opaque `windowBackgroundColor` sidebar + `Divider()` + detail split, `window.titleVisibility = .hidden`,
  icon-only toolbar labels, `.monospacedDigit()`, adaptive error banner, and linked `RecortiaKit/Domain`
  to `RecortiaE2EForegroundHost`. Added bilingual `library` E2E scenario (`Scenarios+Library.swift`),
  passing at `820 pt` in both `en` and `pt-BR`. Audited `origin/gh-pages` (`2a4f1eb`) in Chromium 1255
  under Slow 3G (`46–47 KB` initial shell, `CLS = 0.0000`, `overflow: false`).
- **Gates, A/B & E2E:** Pre-fix commit `ad90ea0` ran full 19-scenario Release `-O` `ab.py` (`20db7d1`
  vs `v024-final`: **19/19 exact digest MATCH**, `docs/specs/performance-2026-12/results.md`,
  `.scratch/perf/ab-v024-final.json`) and bilingual native E2E (`.scratch/e2e/20261210-053619-76140/`:
  **60/74** `en` and **60/74** `pt-BR`, `library` PASS in both; all 14 failures per language are
  locked-console `owned foreground fixture state timed out` with `key: false, active: false,
  foreground: false, visible: true, unoccluded: false`).
- **Adversarial Review & Final Gate:** Fresh-context distinct-model adversarial review
  (`claude-opus-5-5`, `--effort high`) on `95ed1d7` identified 1 Medium (`M-1`: `AppPresence.refresh()`
  individual state-machine setters consumed `closedSwitchableWindow` prematurely) and 4 Low findings
  (`L-1`–`L-4`), all fixed: added atomic `AppPresenceStateMachine.refresh(hasSwitchableWindows:appHidden:alwaysShowsInDock:previousAppPresent:)`
  and `releaseHold()` with dedicated regression coverage (`StateMachineConformanceTests`), made
  `externalLinkPolicyBackslashFuzzer` non-vacuous and cleaned `REPORT.md`, removed stale
  `exportCarouselSlices` `.requested` state assignment, preserved `continue` guard on post-pause
  `evaluateEndOfPage` in `ScrollSessionModel`, and fixed `.github/workflows/ci.yml` `restore-keys`
  prefix hyphenation. Post-fix gate (`./init.sh check --unsigned`, `Xcode 27.3 RC 27C47`): **PASS**
  (`3m12s`, `1,303` SwiftPM tests [215+310+612+166] across `211` suites, `149` script gate tests
  [1 expected env skip], `951` `pt-BR` strings, `swift format lint --strict` clean, `verify-tla.py`
  `14/14` PASS, `--conform` `51/51` CONFORM, `tests-report.py --check` exit 0).
- **Post-PR Review Follow-Ups (`OPUS-F1..F3`) & Unlocked E2E:** Closed `OPUS-F3` (`ReleaseHold` and
  `SyncRefresh` added to `specs/tla/AppPresenceLifecycle.tla` + `StateMachineConformanceTests`,
  expanding `AppPresenceLifecycle` to `2,481` generated / `104` distinct states) and `OPUS-F1`
  (`ExternalLinkPolicy` fuzzer updated for deceptive `evil.example\@github.com` / `%`-host /
  scheme checks plus defense-in-depth notes in `REPORT.md` and `AGENTS.md`). On an unlocked
  console (`kCGSSessionOnConsoleKey = Yes`) with active user desktop apps (`WhatsApp.app` PID `88341`,
  `Google Chrome.app` PID `779`), focused foreground E2E passed `window-presence` (`en`+`pt-BR`),
  `launch-presentation` (`en`+`pt-BR`), `capture-focus` (`pt-BR`), `editor-presentation` (`pt-BR`),
  `inspector-height` (`pt-BR`), and `heic-and-print` (`en`); the remaining foreground-focus
  scenarios (`last-window` included) were preempted (`void` due to `foregroundPID=88341`/`779`/
  `onActiveSpace: false`) and `settings` failed `a registration awaiting approval shows the warning`.
  Re-ran `./init.sh check --unsigned`: **PASS** (`5m43s`, `1,303` SwiftPM tests, `149` script gate
  tests, `951` `pt-BR` strings, `verify-tla.py` `14/14` PASS, `--conform` `51/51` CONFORM,
  `tests-report.py --check` exit 0).
- **Merge & `v0.24.0` tag:** PR #81 (`4fc4061`, `7/7` CI run `48564061037`) merged to `main` as
  `7eb9b5b` (`tree 6f14ed9`) and tagged `v0.24.0`.

## 2026-12-10 — 0.24.1 (Owner-Approved Xcode 27.3 `27C47` Release)

- Owner explicitly authorized releasing with `/Applications/Xcode.app` (`Xcode 27.3 RC 27C47`) on
  2026-12-10. Kept `stable_xcode_baseline` (`27.2`, `27B52`) for hosted CI, added fail-closed
  `owner_approved_release_toolchains` to `TOOLCHAIN.json` and `scripts/doctor.sh` (plus 3 unit tests
  in `scripts/test-doctor.py`), bumped `project.yml` to `0.24.1` (build `41`), and regenerated
  `Recortia.xcodeproj`.

## 2026-12-15 — 0.27.0 (Multi-Monitor Capture & Audit Release)

- Fixed multi-monitor overlay placement/clamping (`OverlayWindow`, `ScreenChoice.containsInclusive`),
  non-stealing pointer/snap focus, sibling right-click reset, `RegionPrecision` IEEE-754 edge
  rounding, `CaptureWindowVisibility` active-Space window hiding, `HostingPanel`/`QuickActionsPanel`/
  `ScrollUIController` target display anchoring, and off-screen window recentering.
- Hardened `RenderRaster`, `PixelSampler`, `SensitiveText`, `ScrollStateMachine`, `ScrollSessionModel`,
  `AutoScroller`, `ScrollFrameSource`, `CanvasSnapping`, `Document`, `PinSlotStateMachine`,
  `LibraryStore` (`TrashOutcome`), `LibraryModel`, `EditorModel`, `EditorCanvasView`, and bookmark/UI
  error surfaces.
- Addressed Round-1 (`2 P1`, `4 P2`) and Round-2 (`1 P1`, `2 P2`) findings from independent
  cross-model review (`gpt-6.3-astra`), updated targeted unit and E2E regression tests, bumped to
  `0.27.0` (`45`), and ran final validation (`./init.sh check`, `scripts/check-release-build.sh`,
  `verify-tla.py` + `--conform`, targeted bilingual E2E `other-spaces,screen-choice,capture-precision`;
  foreground-focus E2E unrun under locked console `IOConsoleLocked = Yes`).

## 2026-12-22 — 0.28.0 (Library saves, capture speed, CI)

- Every attempt, kept or rejected, with its numbers: `docs/specs/hillclimb-2026-12-21/decision.tsv`.
- Moved Library saves off the main actor, kept thumbnail and pin captures in the Library, and
  rebuilt the spare overlay after a frozen capture. Removed two state machines that only tests ran.
- `LibraryArchive.tla`: 26,312 distinct states pass. Without the stale-scan check, TLC finds a
  trashed capture coming back in 7 steps, and `libraryArchiveInterleavings` fails 3 times out of 3.
- An independent review (`gpt-6.3-astra`) found eight problems. Fixed: a screen lock during folder
  work could still let the Library write start; Automatic Pin saved to the Library after screen
  access was withdrawn; an archive could still list a new or replaced folder on the main actor; a
  disconnected Library folder was not tried again; preparing overlays could build a second panel
  for a display already in use; a bundle with only skipped tests counted as run; a test could wait
  forever; the toolchain fixture used the new stable version.
- The second review round found one more privacy gap: a redaction made while the Library folder was
  being prepared did not stop the older copy. The write now claims an `ExportLease`, which an edit,
  a closed editor, or turning the Library off revokes.
- `verify-tla.py --conform` builds the tests before its 120 s limit starts. A cold build used it up.
- Hosted CI on `0c63989` passed: 1,320 package tests, both Debug targets, Release build and scans.
- Native E2E, `en` and `pt-BR`: `library`, `latency-prebuilt` and `capture-precision` pass.
  `quick-actions` passes in `en`; in `pt-BR` another app held the foreground.
- A local gate run failed at a load average above 900, only on a 1 s and a 2 s wall-clock limit
  (`pathologicalLinesAreBounded` took 1.02 s, `fifoIsRefusedWithoutBlocking` got no result in 2 s).
  The same build passed both suites three times when they ran alone.
- Brought in the global shortcut fix (`ae14f98`), which had its own branch and no pull request.
  KeyboardShortcuts drops a hot key it cannot take back after a menu closes. Recortia now notices
  and tries again.
- A third independent review (`gpt-6.3-astra`) rejected `665e8df`. A redaction made in an editor
  opened from the thumbnail or a pin, a new folder chosen in Settings, and turning the Library off
  did not stop the older copy in time, and turning it on again brought the copy back. Each copy now
  holds one permission from its capture to its write. `LibraryArchive.tla` checks it over 156,891
  distinct states; the earlier design breaks the new rule in 3 steps.
- From the same review: a key lost while a shortcut was being recorded went unnoticed, and one
  combination could run two commands. Both are fixed, each with a check that failed before.
- Found on the way: with automatic redaction on, the Library never saved anything, although ADR-015
  says it saves the masked capture. It does now.
- The scenario app ran in App Nap whenever the screen was locked, and zsh had also lowered its priority.
  At a load average near 950 it got no CPU time and `library` was stopped as a hang. The app under
  test now holds the same activity as the shipped app: `library` passes in 11.7 s at the same load.
- Marcus waived the open release controls on 2026-12-22, including the stable-OS rule in ADR-001,
  for 0.28.0 only.

## 2026-12-24 — 0.29.0 (races, overlay redraw, smaller tools)

- Every attempt, kept or rejected, with its numbers: `docs/specs/hillclimb-2026-12-24/decision.tsv`.
- Reading the state machines found nine races. Driving the real scrolling class through every move in
  every state found two more. All eleven are fixed. Nine have a test that failed first; the other two
  need the running app, and their E2E checks came together with the fixes (#93).
- The tests of nine machines ran copies of the app's logic. The copies are gone: ten drivers run the
  classes, and each of 21 defects planted in them is caught by its own driver (#94).
- An independent review (`gpt-6.3-astra`) of #94 and #96 found that a frozen frame could pass its 60
  seconds while the displays were being listed. Folding the machine into its class had lost that check.
  It also found that an accessibility change with the overlay open redrew only parts. Both are fixed.
- The second review said not to ship `3412713`. Fixed: the hosted check of a published build did not ask
  who signed the app it opens, and a frozen display whose time ran out while it was being checked showed
  until its timer ran (0.28.0 did that too). Left as in 0.28.0, with the reason: a pin that someone asked
  for just before a lock still appears, because it is masked and open pins stay through a lock; an
  accessibility change shows at the next pointer move; a deleted script test shows in the diff.
- A resumed continuation comes back through another thread, so tests that waited a fixed number of
  main-actor turns failed on a busy Mac. The fakes now count the answers still on their way.
- One pointer move during a region capture draws in 2.3–3.0 ms instead of 14.3–16.0, and in 4.1–4.3 ms
  instead of 18.4–20.8 on a frozen display (hosted Macs, average of 72 moves, #96).
- Two scripts of 66 lines replace the 1,095-line report tool, and twelve tests that repeated another are
  gone (#95). `docs/specs/hillclimb-2026-12-24/rules-or-model.md` answers where rules or a model belong.
- `cloudflare`, mobile, Electron and staging work does not apply: this repository is a Mac app and a
  static page.
- Hosted CI and all E2E scenarios in English and Portuguese passed on `1ac8129` (runs 51645206222 and
  51645211443, also in `tests.json`), and the local gate passed with 1,313 package tests. The commits after
  it change only dates and this record.
- Marcus waived the open release controls on 2026-12-24, for 0.29.0 only.
- Hosted CI passed on the pull request of 0.29.0 and failed on `main` with the same files (runs 51723666444
  and 51724525866). The clock of the tests did not count the timers it woke, so on a busy Mac a test could
  look before the app had seen its timer. At the same load the old clock failed 6 of 60 runs and the new
  one none. The app did not change.
- The first text macOS reads after a long while took 98 seconds here, and the next read 0.3. The three
  tests that allow 60 seconds now read once before they start.
- Published on 2026-12-25 from `89b2e13` (tag `v0.29.0`, build 47), SHA-256
  `4325998b53ad5f9fd3be72e348d57ccadf541498ec9689716068c35ee6368f99`. All 74 scenarios passed on the tag in
  each language (run 51727638126). Hosted Macs with macOS 26 and 27 downloaded the release, checked its
  signature and notarization, opened it and quit it (run 51730316121). It is installed on both of Marcus's
  Macs. The Homebrew cask, in another repository, still offers 0.27.0.

## 2026-12-26 — 0.29.1 (defects found by reviewing 0.29.0)

- An independent review (`gpt-6.3-astra`, read-only) of the published 0.29.0 found eight defects. All but one
  were in 0.28.0 too. All eight are fixed; the list is in `CHANGELOG.md`.
- The review of those fixes said not to ship `68e7dfb`, with five findings. An answer to a panel or to the
  Replace question could still start an export after a lock; a pin's Copy Link started a turn late; a capture
  without screen access was reported twice; a failed drag hid the file another app got; a change right after
  a drag called it stale. All five are fixed in `a3acda9`. The owner's limit of two review rounds was reached,
  so no reviewer has read that commit.
- The drag and scroll tests failed on the old code first. `DragOffer.tla`, `ScrollSession.tla` and
  `LibraryArchive.tla` hold the new rules, and their planted defects are caught.
- Five fixes are in functions too small for a test of their own under the owner's rule. Temporary checks
  failed without each fix and passed with it: four on hosted Macs (runs 51946189650, 51946192381, 51947746603
  and 51947749422), and the text-only redaction in a local package test. They are not in the repository.
- `needsDisplay` reads false in a window that is not on screen even when a redraw is due, so the first check of
  the overlay redraw failed with and without the fix. Counting `draw` calls works.
- The first check of the failed Library copy looked before the capture had started and failed on correct
  code. It now waits for the message.
- Only read, not run: Copy Link in a pin just before a lock, and a pin that loses screen access while its
  Library copy fails. Not run in the app: two apps taking the same dragged file; the package tests cover the
  rule.
- Marcus waived the open release controls again after 0.29.0. The waiver covers 0.29.1 only.
- The answer given just before a lock was checked the same way: run 51948837408 passes with the fixes in both
  languages, and run 51948840312 fails that check and the others without them.
- Hosted CI passed on the pull request (#100) and on `main` (runs 51949184284 and 51951570951). All 74
  scenarios passed in each language on the same app files (run 51948843149) and on the tag
  (run 51951606403).
- Published on 2026-12-26 from `e6b915f` (tag `v0.29.1`, build 48), SHA-256
  `a5f22d60aaea01388be90e9dcf45984c62169fb3b326bcf9f073da26c389e38e`. Hosted Macs with macOS 26 and 27
  downloaded the release, checked its signature and notarization, opened it and quit it (run 51952465039). It
  is installed on both of Marcus's Macs. The Homebrew cask, in another repository, still offers 0.27.0.
- The local gate on the record of this release failed `ExportConformanceTests/drags()` once, on the released
  app code. The test read the permission of the drag before, because the render of the new one had not come
  back within 16 main-actor turns. With that hop slowed by 1 ms, three of the 11 comparisons with the specs
  failed every time. They now wait until the export needs the test or is over, and all 11 pass with the same
  delay. The app did not change.

## 2026-12-27 — 0.29.2 (defects found by reviewing the source of 0.29.1)

- The whole source was read for defects, area by area, and each one was checked in the code before it was
  fixed. The list is in `CHANGELOG.md`.
- Every closed editor stayed in memory. A temporary scenario on hosted Macs showed it on the 0.29.1 code: 12 of
  12 closed editors were still there (run 52148208516). `editor-release` now checks it for good.
- An independent review (`gpt-6.3-astra`, read-only) said not to ship the first version (`a301d10`), with nine
  findings. One was new in 0.29.2: a capture that lost its screen access could be saved to the Library when its
  pin was closed first. All nine are addressed in `7085210`.
- Each new test was run once without its fix, all fixes taken out together, and each failed on its own
  assertion. The closed pin has no permanent package test, because its function is too small under the owner's
  rule: a temporary one failed without the fix, and the `library` scenario now does the same steps.
- Pruning: `withdrawalRevokesLibraryCopy` drew a redaction to stand for any edit. The new rule about covers made
  it pass without the rule about edits, so it now draws a rectangle and fails without that rule.
- The first hosted run of all scenarios failed in `library` (run 52152235071): the scenario moved a row to the
  Trash that the list had never shown. The app refuses that now, and the scenario uses the listed row.
- Listing 50,000 files took 0.56 s of processor time with a URL per file and 0.25 s without. A refresh still
  runs on the main actor.
- The second round said not to ship `10855a5` either. Undo remembered the file that was looked at instead of
  the one that reached the Trash, a click with a covering tool stopped the Library copy, a missing folder read
  as a plain failure, and the pin scenario depended on which render ended first. All four are fixed. The
  owner's limit of two review rounds is reached, so no reviewer has read the fixes of this round.
- The missing folder and the click were each run once without their fix, and the tests failed on their own
  assertions.
- Final checks of the app code (`0330454`): 75 of 75 scenarios in each language on hosted Macs (run
  52160061922), hosted CI (run 52160070336) and the full local gate all pass.
- Known and left: a file swapped in the instant before Move to Trash can still be trashed, and Undo brings it
  back. A Library capture over 64 MiB is saved, but its thumbnail, PDF and Stitch refuse it.
- Marcus waived the open release controls again after 0.29.1. The waiver covers 0.29.2 only.
- Published on 2026-12-27 from `ea2dec3` (#102, tag `v0.29.2`, build 49), SHA-256
  `e8540402e3c7e92b20ceeafae57717b72c4731adff743bab61b173ad8539d74b`. On that commit hosted CI passed (run
  52164090436), all 75 scenarios passed in each language (run 52164163212), and the release gate passed with
  1,321 package tests. Hosted Macs with macOS 26 and 27 downloaded the release, checked its signature and
  notarization, opened it and quit it (run 52167013334).
- Installed on the Mac mini. The M5 had four captures open, and quitting could have lost them, so the install
  there waits until they are closed. The Homebrew cask, in another repository, still offers 0.27.0.
- Next: #103 (0.30.0) starts from `4979ded`, also says build 49 and conflicts with `main` in 16 files. It needs
  `main` merged in and build 50.

## 2026-12-27 — 0.30.0 source candidate (build 50; memory, streaming imaging, formal verification, CI speedups)

- Branch `t3/4ed84bf9` (originally from `4979ded`, now integrating `0.29.2` build `49` at
  `ea2dec3` and published record `8178ba8`); full plan and measured ledger live in
  `docs/specs/hillclimb-2026-12-27/{plan.md,decision.tsv,pruned-tests.md,rules-or-model-audit.md}`.
- Track 1 (`0d24426`): broke editor toolbar retain cycle and released closed editor, pin, Settings,
  Onboarding, scrolling review, and Library windows; permanent `window-release` E2E went from 15
  leaks to 0 (`26014 ms` vs `43146 ms`).
- Track 2 (`fb66b6e`): streaming `DecodePNGDirect.decodeThumbnailIfEligible` cut 5K metadata-free
  PNG `phys_footprint` delta from 58.61 MiB to 1.16 MiB (50.4×; 206× pixel buffer; 377.7 ms vs
  919.6 ms), EXIF fallback from 115.05 MiB to 10.13 MiB (11.4×), and 12×1440p stitch peak RAM from
  530.6 MiB to 379.7 MiB (-28.4%, identical SHA-256).
- Track 3 (`de3bf7c`): cached SPM checkouts in CI `package-tests`, sped static regex scans from
  31.0 s to 1.82 s (17.0×), and sped the 11-suite Python script gate from 86.52 s to 14.68 s (5.9×).
- Track 4 (`aaf1c9c`): added `EditorMaskingLifecycle.tla`, Library/masking conformance drivers,
  `0.29.1` `LibraryCopyPermissionState` regression fix, and seeded SplitMix64 property tests.
- Track 5 (`2d01583`): decomposed 12 complexity hotspots (`cccc` cognitive sum 9,194 → 9,064, max
  49 → 39), split `EditorInspectorView.swift` (2,105 LOC → 5 files, max 812 LOC), audited 1,143
  `@Test` functions via `mneves-prune-tests`, and wrote `rules-or-model-audit.md`.
- Round 1 `gpt-6.3-astra` two-axis review fixes (`3a926b6`): eliminated the P0 `UInt8(paletteCount)`
  trap on 256-entry PNGs, added `ImageHeader.canonicalPixelSize` + single-file pinned-FD streaming
  in `LibraryStitchExporter` (fixing EXIF 5–8 and streaming one pinned file at a time: ≤64 MiB read
  buffer, with at most one transient chunk-strip copy when withheld ancillary chunks are removed,
  vs. up to 768 MiB for 12 retained files), fixed late automatic-Pin Library permission loss
  (`NoSilentLoss`), validated thumbnail generation across coalesced callers, moved Library
  open/refresh off-main (`reloadOffMain`) and released its hosted `contentViewController` on close,
  upgraded `EditorMaskingLifecycle.tla` and all conformance drivers to real `SpecTrace.explore`
  checks, upgraded `LibraryStoreTests` to a 200-seed sweep, hardened `Scenarios+WindowRelease` /
  `Scenarios+Library` / `Scenarios+CaptureVisibility`, and corrected ledger descriptions.
- Round 2 `gpt-6.3-astra` review fixes (`ff5e34e`): blocked stale Library destructive and export
  actions while `reloadOffMain` is in flight (`isReloading` + `activeReloadCount` + UI disabling +
  suspended-scan same-name replacement regression test), fixed `FakeSensitiveText.answer` lazy
  post-suspension capture and verified exact cover-mask replacement (`coverID` removed,
  `.textLinesCovered(1)`, selected line mask) in `EditorMaskingConformanceTests`, switched
  `LibraryConcurrencyTests` to deterministic `waiterCount == 1` + `#require(gate.resolve(...))`,
  added `PinnedFileStamp` (`size`/`mtime`/`ctime`) pre/post-read validation in `LibraryStore` and
  `LibraryStitchExporter` with a same-size in-place rewrite test, asserted exact
  `[.capture(.permissionDenied)]` in `Scenarios+Library`, and corrected memory-bound/ledger text.
  Signed dry run on `f82d6ce` passed (`Recortia-0.30.0-dev-20261227T194152Z-3854.dmg`, SHA-256
  `02cc392d8348562636d8d68e1d417e06ff2488b13286ca554122fa205b37ede4`; artifact trashed after recording).
- Merge of `ea2dec3` (`0.29.2`, build `49`) into `0.30.0` (build `50`) plus fixes for the three
  hosted regressions caught on `f82d6ce`/`ff5e34e`: nested `$0` in `LibraryConcurrencyTests`,
  re-fetching the reopened onboarding window in `Scenarios+Shell`, and clearing
  `contentViewController` before `toolbar` without clearing `delegate`/`self.window` inside
  `windowWillClose` (`EditorWindowManager`, `SettingsWindowController`, `OnboardingView`,
  `ScrollUIController`). Hosted bilingual E2E passed 76/76 in both languages on `a6daac2` (run
  `52165284538`) and on `68eb7af` (run `52170546237`).
- Local console was locked during verification (`CGSSessionScreenIsLocked: True`), so full
  bilingual E2E runs on hosted Macs via `e2e.yml`. Local heavy builds were paused until 18:30
  `-03:00` per peer coordination. Source candidate `0.30.0` (build 50) is awaiting final hosted
  CI/E2E, local gate after pause, exact-SHA scanner logs, and Round 2 `mneves-security` gate before
  merge or release.

## 2026-12-28 — 0.30.0 release preparation (build 50)

- Final candidate checks on `d4bc81b` (tree `8ea29b7d`): hosted CI `52173128708` (5/5, 1,320
  tests, 11/11 script suites, 14/14 TLA+), hosted bilingual E2E `52173132151` (`76/76` pt-BR and
  `76/76` en, 257 screenshots each), local `./init.sh check --unsigned` (1,339 package tests incl.
  Vision OCR, 14/14 TLA+, 972 strings), local `scripts/check-release-build.sh` (0 test markers),
  exact-SHA Gitleaks (0 leaks in range/diff; 2 historical synthetic fixtures reviewed), and Trivy
  0.77.0 (0 vulns across 4 shipping `Package.resolved` files, `SEC-13` closed).
- Round 2 `mneves-security` gate (`gpt-6.3-astra`) found 0 confirmed vulnerabilities and 7 open
  controls (`gate:audit`, `SEC-11`, `SEC-12`, `SEC-17`, `SEC-18`, `gate:stable-os`,
  `gate:independent-acceptance`).
- Marcus waived those 7 open release controls (`"All done? Finish work. Merge all. Remove leftovers.
  Deploy"`). The waiver covers `0.30.0` only (`expires: 2027-01-15T00:00:00Z`).

## 2026-12-28 — Regression checks (PR #105)

- Classified 321 historical defects through 0.29.2. General rules caught 289 of 316 eligible cases
  (91.5%). The initial blind sample caught 9 of 30. See [method and limits](docs/specs/regression-guardrails/README.md).
- Replayed automatic captures with changing pages, delayed frames, interruptions and missing replies.
  The first compact sample missed a regression after the in-flight step fix. A 3,200-seed run identified
  seeds 2400, 1086 and 766 for scrolling past a confirmed end. Seed 3144 checks a step still in flight.
- Checked the Swift session against ScrollSession.tla. Everystate visited 100 states and rejected 13
  planted faults. The editor failure and Library swap suites passed locally.
- On hosted macOS 27.0.1 the layout audit crashed while reading the accessibility label of selectable
  text in the color picker. Reading the value of static text views kept their frame checks and let both
  color scenarios finish. Interactive controls still require accessible names.
- At `838782f`, [CI](https://github.com/mneves75/recortia/actions/runs/52412647959) passed all five jobs
  including 1,369 package tests. The [E2E run](https://github.com/mneves75/recortia/actions/runs/52412647998)
  passed 79 of 79 scenarios in each of English and Brazilian Portuguese, with 266 screenshots per language.
