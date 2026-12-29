# Changelog

All notable changes to Recortia are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

Each section covers one published release, except a section whose first line says it is a source
candidate: that one is recorded before it ships and is never published from here. Candidates that
were never tagged (0.9.1, 0.10.0, 0.12.0 and 0.12.1) are folded into the release that first shipped
their changes, and the 0.9.0 betas into one section. Build, gate and installation evidence for
every candidate is in `BACKLOG.json`.

On 2026-10-16 the repository history was squashed into one commit and the releases before
0.12.2-beta1 were withdrawn from GitHub; their sections remain as a record of what changed.

## [Unreleased]

**Privacy**

- Mask an AWS access key when the text beside it touches it on screen.
- Mask an address, a card or phone number and a session token when the text recognizer splits it after a dot.

**Editor and export**

- Draw every picture in its own colors. When two pictures were drawn at the same moment, such as a preview and
  an export, a smooth shape could take the color of the other one from some row on.
- Keep the edge of a framed picture opaque when a blur or an erased area reaches it.
- Turn off Undo and Redo while Output Preview is shown, text is typed or masking runs, where they did nothing. The
  menu of an object in the sidebar does the same with Delete and Arrange.
- Keep Pin available while an export runs; the two do not share anything.
- Say why a pinned image could not be opened in the editor. Nothing happened before.
- Keep the exports off while a picture cannot be drawn. Another export size turned them on again.
- Tell VoiceOver the name of the Save button in the toolbar, also after the button changed, and what is running while
  an export or a text recognition runs.
- Keep a long message off the picture: it takes the place of the size and the zoom until it is dismissed. In a small
  window it covered the end of a tall capture.
- Free the memory of a closed editor and of a closed pin after a menu was opened in it. The picture stayed in memory
  until Recortia quit, or until another editor was used.
- Draw the border of the image you drag out as clearly as other borders when Increase Contrast is on.
- Keep the message about a failure until you dismiss it when other work ends after it. A pin or an export that ended
  well took its place, also when nobody had read it yet.
- Say nothing when a background image or an automatic step fails after another choice replaced it, or in an
  editor that is closed.

**Capture and settings**

- Offer Freeze only while an area is being selected.
- Ignore a choice made in a capture window that still showed the previous capture.
- Name the Library, and the save and Library folders, in the message about settings that could not be verified. They
  were turned off and cleared without being mentioned.
- Show in Settings that Accessibility was allowed as soon as you come back from System Settings. The pane went on
  saying that it was not. On macOS 27.0, give VoiceOver the new answer too.
- Write the permissions into the diagnostics file again after it was deleted.
- Label a scrolling capture as partial when it was stopped after a view that could not be joined, or when the page
  was scrolled to its end during a pause. Both were labelled complete.
- Keep the last view of a scrolling capture when a page with something moving on it, such as a cursor, stood still
  for a moment and then went on to its end. The capture could end before that view and be labelled complete.
- Give automatic scrolling time to move again when the page loads more content or a scroll is still in progress.
  A busy app that misses an end-of-page check no longer causes an extra scroll past a confirmed end.
- Turn off the default framing buttons while the settings come from a newer Recortia, like the framing recipes and
  the saved colors. The framing seemed saved and was gone after the next start.
- Forget a damaged recognition language. It became another language at the next start.
- Write six Brazilian Portuguese titles in the editor in sentence case, like the others.

**Checks**

- Hold the app to rules that apply to every feature instead of one test for each past mistake: see
  `docs/specs/regression-guardrails/README.md`.
- Stop a build on any warning, and run the app scenarios on pull requests that touch the app.

## [0.30.0] - 2026-12-28

Build 50.

- Release closed editor, pin, Settings, Onboarding, scrolling review, and Library windows cleanly
  instead of retaining their AppKit/SwiftUI hierarchies in memory (breaking the editor toolbar
  retain cycle and dropping cached Library thumbnails and hosted view controllers on close). Added
  the permanent `window-release` E2E scenario.
- Stream PNG Library thumbnails directly via a validated single-pass box filter (cutting 5K
  metadata-free PNG incremental footprint by 98.0%, 50.4×, and pixel buffer by 206×; 11.4× on the
  EXIF-metadata ImageIO fallback), enforcing identical `SEC-43` container, `iCCP`, animation,
  palette (including 256-entry indexed PNGs), and inflation-bomb checks. Bound concurrent Library
  thumbnail decoding to 4 slots and validate generation across coalesced callers.
- Switch Library stitch to two-pass streaming over pinned file descriptors and canonical EXIF
  dimensions (supporting EXIF orientations 5–8, cutting 12×1440p stitch peak RAM by 28.4%, streaming
  one pinned file at a time — ≤64 MiB read buffer, with at most one transient chunk-strip copy in
  `DecodeContainerHeaders.decodableBytes` when withheld ancillary chunks are removed, vs. up to
  768 MiB for 12 retained files — and checking pinned `size`/`mtime`/`ctime` across both passes).
  Add per-page `autoreleasepool` scoping in `LibraryPDFExporter`.
- Refresh the Library window off the main actor (`reloadOffMain`) with stale-revision retry,
  folder-identity checks, and action guards (`isReloading`) that disable destructive and export
  actions until the fresh scan applies.
- Fix the `0.29.1` Library-copy silent-drop edge cases: report real copy failures whenever
  screen-permission denial was not already shown for that capture, revoke the Library lease
  immediately on permission loss in automatic Pin, and report permission denial once on late
  permission loss after pinning completes.
- Add `EditorMaskingLifecycle.tla` (independent `autoState`, `textRunning`, and `closed` state,
  catching 4 planted bugs; 14/14 specs total) and real `SpecTrace.explore` conformance drivers for
  `EditorMaskingLifecycle`, `LibraryThumbnail`, and `LibraryArchive` (single-writer full and
  two-writer concurrency), plus 4×200-seed SplitMix64 property tests (`ExportLease`,
  `RegionPrecision`, `EditorWindowSizing`, `LibraryStore`).
- Decompose top cognitive-complexity hotspots, split `EditorInspectorView.swift` (2,105 LOC) into
  5 cohesive section files (max 812 LOC), cache SPM checkouts in CI `package-tests`, and speed up
  static scan tests (17.0×: 31.0 s → 1.82 s) and Python script test suites (5.9×: 86.52 s → 14.68 s).

## [0.29.2] - 2026-12-27

Build 49.

**Privacy**

- Refuse Copy, Save, Print, Drag, Pin and slices while an area that hides pixels is being drawn. The canvas
  showed it covered, but the exported image still had the pixels under it. An automatic export and the Library
  copy stop then too.
- Find a phone number written with a typographic dash, and an address or number that Vision splits after a dot
  or reads together with the word beside it, when masking new captures automatically.
- Keep nothing of a capture when screen access is withdrawn while its image is being prepared.

**Editor**

- Let go of an editor when its window closes. Every closed editor stayed in memory until Recortia quit.
- Show Output Preview at the export scale chosen in Settings, and fit the whole framed image with Zoom to Fit.
- Follow Shift, Option and Command while the pointer stands still during a drag.
- Cancel a drag with Escape before it has moved anything, and with Return keep the shape where it was.
- Keep a background chosen while an image for it is still being read.
- Say that a framing recipe cannot be saved when a newer Recortia wrote the settings. It was lost at the next
  start.
- Tell VoiceOver that automatic masking is under way.
- Keep the dark tint of a blurred background from replacing it where the capture is transparent.

**Library**

- Leave a file alone when it changed after the list was read. Move to Trash, PDF and Stitch took whatever file
  had that name by then.
- Clean up only the captures the search or folder filter shows.
- Keep Undo for a capture whose name another file has taken, and say so.
- List the newest captures when a folder holds more than 10,000. Some of them were missing.
- Stop a PDF or Stitch export when the screen locks or the Mac goes to sleep, before it writes.
- Report a copy that failed before a lock, also when the lock comes while the folder is listed again.
- Name the app of a captured window in its folder, also when another app has the menu bar.
- Shrink the number on a very small capture in a stitched image. It covered the capture.

**Capture and pins**

- Mark each join of a scrolling capture where it is when the page has a fixed footer.
- Show no pin that was still being drawn when the screen locked or the Mac went to sleep.
- Finish opening an image and writing a PDF or stitched image before Recortia quits after its last window.
- Drop a choice in the Capture menu when the screen locks before it has started.
- Report a partial file that one app's failed drag left behind, also when another app received the image.
- Leave room for a message over the thumbnail of a very wide capture.

## [0.29.1] - 2026-12-26

Build 48.

- Report a Library copy that could not be written. It failed without a word, and a capture whose
  thumbnail had closed was lost.
- Save Library copies as PNG, as Settings says, also when exports are JPEG or HEIC.
- Stop a copy, save, print, drag or text reading that was asked for just before the screen locks. It
  could begin after the lock.
- Start no export from an answer given just before the screen locks, such as Replace or a chosen folder.
- Stop looking for text lines when the screen locks or the Mac goes to sleep. A text-only redaction then
  keeps its whole area covered.
- Take the file back at once when the Drag to Export panel closes. Another app could still receive it
  for a moment.
- Report the file an app received by dragging also when the write for another app failed first, and do not
  call a finished drag stale because the picture changed right after it.
- Scroll the page once per captured view. Resuming while a view was being matched scrolled it twice,
  which could lose the part both views share.
- Ignore a selection that belongs to a region capture another one has just replaced.
- Redraw the region overlay as soon as Reduce Transparency or Increase Contrast changes, not at the next
  pointer move.
- Show no "0 frames" line in the scrolling panel before the capture starts.
- Compare the build number of each published release with its tag on the hosted Macs.

## [0.29.0] - 2026-12-25

Build 47.

- Keep scrolling when a frame arrives while Recortia is still sending a scroll step, and after a quick
  Pause and Resume. The page used to stand still until the two-minute limit ended the capture.
- Wait for a slow match before scrolling on. The page could scroll past what the next frame can join,
  or the capture could end as "stopped moving" while the frame being matched showed new content.
- Do not end a scrolling capture because the page looks still while a scroll step is under way.
- Keep the first view of the page when a scrolling capture is paused before that view arrives. The
  result used to start further down.
- Withdraw a scrolling capture that still waits for the permission check when the screen locks or the
  Mac goes to sleep. It used to open its selection later, unasked.
- Stop reading text and QR codes in open editors when the screen locks or the Mac goes to sleep.
- Report a drag to another app after the file is written or refused. A file that arrived late could be
  reported as canceled.
- Finish the Library copy when the thumbnail closes before that copy is written. It was lost.
- Create no Library folder for an app when the save it was meant for was withdrawn.
- Start a region capture without the selection of the capture it replaces.
- Redraw only what changes when the pointer moves during a region capture, not the whole display.
  Drawing one move takes about 3 ms instead of 15, and about 4 ms instead of 20 on a frozen display.
- Update Sparkle to 2.11.1, which hardens how it applies delta updates and decodes signatures
  (GHSA-gp69-q8j4-86h7).
- Check every TLA+ spec, and the Swift state machines against them, in the local gate and in hosted
  CI, with a pinned Everystate. Both ran only by hand before.
- Check each published release on hosted Macs with macOS 26 and macOS 27: signature, notarization,
  opening and quitting (`.github/workflows/published-app.yml`).

## [0.28.0] - 2026-12-22

Build 46.

- Keep global shortcuts working after a menu closes, after a shortcut is recorded and after a
  registration fails. A failed shortcut is now tried again until it registers, and checking its
  state no longer releases the keys.
- Refuse a shortcut that another Recortia command already uses, and name that command. One press
  used to run both. If two commands already share keys, the first one in Settings keeps them.
- Save captures to the Library and list them off the main thread. With 1,000 files and a 4 MB
  capture, the longest pause went from about 1 s to 0.1–0.2 s on a loaded Mac.
- Keep a capture in the Library when its follow-up is the thumbnail or a pin. Only captures that
  opened in the editor were saved before.
- Save the masked capture to the Library when automatic redaction is on. Nothing was saved before.
  A capture whose masking fails is still not saved.
- Drop a Library copy that is still being prepared when its capture is edited or closed in any
  window, when the Library is turned off or moved, and when the Mac locks or sleeps. Turning the
  Library off and on again no longer brings that copy back.
- After a frozen region capture, build the next overlay ahead of time. The first capture after a
  freeze used to wait for a new window.
- Resolve the Library folder only when the folder setting changes, not on every setting change,
  and skip overlay redraws when nothing changed.
- Compress the disk image with LZMA: 3.91 MB to 2.58 MB for the same app.
- Remove two state machines that no app code used, with their TLA+ specs, and other unused code.
  Add `LibraryArchive.tla` for saves that race Trash, Refresh and other saves.
- Run package tests optimized through `scripts/test-packages.sh`, locally and in hosted CI.
  Hosted CI reuses compile results by content and needs one job fewer.
- Keep the end-to-end app out of App Nap, which stalled its runs on a locked Mac.
- Update Sparkle to 2.11.0, which fixes two security advisories. Neither affected Recortia.
- Build with stable Xcode 27.3 (27C47).

## [0.27.0] - 2026-12-15

Build 45.

- Fix multi-monitor region capture, overlay focus, and secondary display windowing:
  override `OverlayWindow.constrainFrameRect` with restoration/autosave disabled and explicit
  re-anchoring, resolve shared screen edges inclusively in `ScreenChoice.pick`, keep active drags
  and selections intact on pointer hover and async `snapFrames` refreshes, mirror clamp notices and
  reset drags via sibling right-click, prevent Return from capturing an entire monitor over an
  undersized active selection, guard `RegionPrecision.resized` IEEE-754 edge rounding with
  `nextUp`/`nextDown`, hide all active-Space `PinPanel`/`DragChipPanel` windows during capture,
  anchor Quick Actions and scroll HUDs/review windows on the capture's own display, and
  deminiaturize/recenter off-screen Library, Settings, and Onboarding windows.
- Harden imaging, domain, scroll, and Library invariants: prove canonical sRGB buffer tightness in
  `RenderRaster.withCanonicalBytes`, cover 1x1 HiDPI sliver tiles via `tilePixelSize`, pass
  presented state into `SensitiveText` layer sanitization for framed blurred captures, enforce
  `.reviewing` phase and preserve `rejectedAppendPartial` across pauses and automatic endings in
  `ScrollSessionModel`, fail closed in `AutoScroller.targetIsCurrent` when occluding window
  metadata is incomplete, clamp `ScrollFrameSource` / `LiveScrolling` target regions cleanly, bound
  `CanvasSnapping` guide coordinates to canvas limits, unify `LibraryStore.trash(_:in:)` around
  `TrashOutcome` so partial Trash preserves every Undo record, skip unsanitized subfolder names in
  `LibraryStore.scan`, renew stale Library bookmarks with localized error banners, commit inline
  text edits on focus loss, add `Open Library…` (`⇧⌘L`), and isolate `last-window` E2E sheet
  contrast under Dark system appearance.

## [0.26.0] - 2026-12-12

Source candidate, build 44.

- Copy sampled sRGB as CSS HSL, HSB or AppKit. Keep the Copy button above the preview,
  reserve the alpha row and give the sample-size menu its own line.
- Reuse concurrent Library thumbnail requests and up to 48 ready images in memory.
  Discard a result if its file disappears or gets replaced on refresh.
- Pack small indexed PNGs into 1, 2 or 4 bits per pixel. Reuse identical rows within
  each strip and keep the 8-bit and true-color fallbacks.
- Build the package in two CI jobs and reuse scroll fixture margins. Release cleanup
  only removes the temporary checkout it created.

## [0.25.0] - 2026-12-12

Source candidate, build 43.

- Reuse Library folder summaries and filtered rows. Keep long folder names to one line
  and ignore cancelled thumbnail loads.
- Use zlib level 6 for indexed PNGs to reduce lossless export and upload size.
- Check visible selection with Everystate and a Swift transition test.
- Pin XcodeGen 2.49.1. Share one SwiftPM cache writer across CI test shards and omit debug symbols there.

## [0.24.2] - 2026-12-11

Release 0.24.2, build 42.

- Show “Sem pasta” for unfiled captures in both pt-BR Library views.
- Preserve selection across Library refreshes for unchanged captures. A replacement at the
  same path gets a new row. Read and sort the root directory once per scan.
- Clear stale rows on scan failure. Reset filters, selection and Trash undo history when
  changing, replacing or disconnecting the Library folder. Keep Undo on temporary read errors.

## [0.24.1] - 2026-12-10

Release `0.24.1`, build `41`. Authorizes the owner-installed `Xcode 27.3 (27C47)` toolchain in
`TOOLCHAIN.json` (`owner_approved_release_toolchains`) and `scripts/doctor.sh` while retaining
`27.2 (27B52)` as `stable_xcode_baseline` for hosted CI, and ships the `0.24.0` distinguished
overhaul cleanly as a notarized Developer ID `.dmg`.

### Changed
- **Toolchain policy (`TOOLCHAIN.json`, `scripts/doctor.sh`, `scripts/test-doctor.py`):** Added
  fail-closed `owner_approved_release_toolchains` support allowing `Xcode 27.3 (27C47)`
  (`release_candidate`, `approved_by: "owner"`) in `stable`/`--release` checks while still rejecting
  betas, unapproved entries, and mismatched Swift compiler versions.
- **Release bump (`project.yml`, `Recortia.xcodeproj`):** Bumped `MARKETING_VERSION` to `0.24.1`
  and `CURRENT_PROJECT_VERSION` to `41`.

## [0.24.0] - 2026-12-10

Source release `0.24.0`, build 40. Requires macOS 26 or later. Distinguished overhaul spanning
Imaging Release `-O` vectorization, four new pure-`Domain` state machines with TLA+ verification,
28-vector security hardening (`SEC-45`–`SEC-47`), macOS 26 Library HIG polish and bilingual
`library` E2E coverage, CI speedup (`xcodegen` `2.49.0`, `actions/cache` `v6.1.0`, `.build` cache,
sharded `ImagingTests`), global cognitive-complexity reduction, and deterministic seeded property
tests.

### Added
- **Formal state machines & TLA+ models (`Specs 11–14`):** Added `ExportLifecycleStateMachine`,
  `AppPresenceStateMachine`, `PinHoverFadeStateMachine`, and `EditorFocusModeStateMachine` in
  `Domain` with matching `specs/tla/{ExportLifecycle,AppPresenceLifecycle,PinHoverFade,EditorFocusMode}.{tla,cfg}`
  models wired into `ExportCoordinator` (`perform` cognitive complexity `57` -> `6`),
  `AppPresence`, `PinPanels`, `EditorCommands`, and `EditorWindowManager`, backed by randomized
  conformance traces in `StateMachineConformanceTests`.
- **28-vector security audit & report ([docs/specs/security-audit-2026-12-10/REPORT.md](docs/specs/security-audit-2026-12-10/REPORT.md)):**
  Added spoofed HEIF/AVIF/SVG/AVI/MP4, `dimg` cycle/duplicate/box-flood, and backslash URL tests
  across `DecodeHardeningTests`, `HEICItemGraphTests`, `LibraryStoreTests`, and
  `ReferenceParityDomainTests`, plus deterministic seeded property tests (`SEC-45`, `SEC-47`, and
  `EditorViewport.clampedBottomInset`).
- **Bilingual Library E2E (`Scenarios+Library.swift`):** Added `library` E2E scenario verifying
  minimum `820 pt` toolbar layout without overflow, Light/Dark adaptive chrome, Grid/List toggle,
  search filtering, and Trash + Undo Trash in `en` and `pt-BR`.

### Changed
- **Imaging performance & `#StrictMemorySafety`:** Vectorized `PNGRowFilter.classify` and
  `tryPaletteEncode` in `ExportEncoder`, decomposed `DecodePNGDirect.decodeIfEligible` (`cccc` `76`
  -> `14`) and `DecodePNGStructure.layout`, and fixed pre-existing `#StrictMemorySafety` warnings
  in `BoundarySnap` and `LibraryPDFExporter`.
- **Security hardening (`SEC-45`–`SEC-47`):** `ExternalLinkPolicy.canOpen` rejects backslashes
  before URL parsing, `SparkleUpdateService.feed` validates feeds via `ExternalLinkPolicy` + HTTPS,
  and `ExportContainerFilter.heic` enforces `maxISOBoxes = 4_096`, overflow-checked `dimg` counts,
  and self-reference/duplicate tile rejection.
- **Library & Editor polish:** Replaced `NavigationSplitView` in `LibraryView` with an opaque
  `windowBackgroundColor` sidebar + `Divider()` + detail split, `window.titleVisibility = .hidden`,
  icon-only toolbar labels, `.monospacedDigit()` metadata counts, and adaptive high-contrast error
  banners; unified `EditorViewport.clampedBottomInset(_:forHeight:)` and linked `RecortiaKit/Domain`
  into `RecortiaE2EForegroundHost`.
- **Complexity & test hygiene:** Decomposed top `cccc` hotspots (`EditorModel+Gestures`,
  `ScrollSessionModel`, `DecodeContainerHeaders`), pruned redundant wrapper test
  `externalLinkPolicyDomain` in `ReferenceParityDomainTests`, formatted with `swift format`, and
  upgraded CI/toolchain (`xcodegen` `2.49.0`, `actions/cache` `v6.1.0`, sharded `ImagingTests`).

## [0.23.0] - 2026-12-09

Source release `0.23.0`, build 39. Requires macOS 26 or later. Floating macOS 26 Liquid Glass chrome
for panels and HUDs, inspired by the floating cards and toolbar of `petekp/vignette` (MIT), keeping
the `RED-01`, `SpacePolicy`, `AppPresence`, `ChromeAppearance` and FP-045 invariants
([docs/specs/liquid-glass-redesign-2026-12/SPEC.md](docs/specs/liquid-glass-redesign-2026-12/SPEC.md)).

### Added
- **Liquid Glass panel backdrops (`LiquidGlassSurface.swift`):** borderless `HostingPanel`s (Quick
  Actions, chooser, countdown, scrolling HUD) and the drag chip sit on a system `NSGlassEffectView`
  placed as a bottom sibling of their content. The system glass adapts itself to Reduce
  Transparency and Increase Contrast.
- **Floating HUD surface (`.floatingHUDStyle`):** material under a neutral tint, a specular top rim
  and an outer keyline, with a solid window-background fill under Reduce Transparency and a plain
  adaptive keyline under Increase Contrast. Shared radius and spring tokens in `DesignTokens`.
- **Focus Mode (View › Focus Mode, `⌥⌘F`):** collapses both editor columns and restores exactly the
  columns that were open before.

### Changed
- **Editor:** the canvas runs to the window's bottom edge under floating size, zoom and notice pills;
  Zoom to Fit, Zoom to Selection, 100 % and anchorless zooms centre the document above them. The
  canvas keeps an outer-only shadow (clipped even-odd outside the document, so transparency
  pixels are untouched) and a keyline that becomes the system separator under Increase Contrast.
  Sidebar and inspector stay opaque columns (decisions 2026-11-20); the toolbar keeps system glass.
- **Capture and pin overlays:** media cards with continuous corners and keylines, compact bordered
  HUD controls, a capsule pin control strip, semantic status symbols in the scrolling HUD, and a
  captioned drag chip.
- **Library, Settings and Onboarding:** unified Library toolbar with hover grid cards, borderless
  Settings separator, material-badged onboarding pages.

## [0.22.0] - 2026-12-08

Source release `0.22.0`, build 38. Requires macOS 26 or later. Clean-room annotation craft,
numbered multi-capture stitching, and sanitized support upgrades inspired by `petekp/vignette`
(reusing Recortia's existing `Annotation.Style`, `ArrowCurve`, `LibraryStore`, `ExportEncoder`, and
`ExternalLinkPolicy` architecture; [docs/specs/vignette-craft-2026-12/SPEC.md](docs/specs/vignette-craft-2026-12/SPEC.md)).

### Added
- **WCAG 2.2 SC 1.4.11 Contrast Halo (`Annotation.Style.contrastOutline`):** Optional high-contrast
  `.white`/`.black` outer keyline halo (`contrastHaloColor` guarantees >= 4.58:1 adjacent contrast
  for every sRGB stroke) drawn in the annotation's single transparency layer across arrows, lines,
  rectangles, ellipses, freehand strokes, and steps (`EditorInspectorView`, `AnnotationRenderer`),
  omitting the field from JSON when off so legacy payloads stay byte-identical.
- **Auto-Straightening Freehand-Fitted Arrows (`ArrowFit`):** Pointer drags with `.arrow` sample the
  drag trail; small jitter below `8.0` document points auto-straightens (`control = nil`), while
  swept arcs >= `8.0` pt fit symmetrically into `Annotation.Kind.arrow(start:end:control:head:)`.
  Holding `Shift` constrains to 45° straight lines; explicit Curved mode retains `defaultControl` for
  straight drags.
- **Draw-then-Type (`NotePlacement`):** Pressing `Return`/`Enter` or clicking **Add Note** in the
  Format inspector while a single arrow, line, rectangle, or ellipse is selected opens an in-canvas
  text note placed beside the mark and clamped within canvas bounds.
- **Numbered Multi-Capture Library Stitch (`StitchLayout`, `StitchRenderer`, `LibraryStitchExporter`):**
  Grid/list multi-select in the opt-in Local Library (`LibraryView`) stitches 2–12 sanitized captures
  via pinned `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` descriptors, `autoreleasepool` decoding, and
  `ExportEncoder`/`POSIXFileSystem.save` into one metadata-free PNG sheet with numbered badges.
- **Report a Problem… (`AppCommand.reportProblem`, `ProblemReportURL`):** Opens a prefilled GitHub
  issue template validated via `ExternalLinkPolicy.canOpen` containing only coarse app/macOS
  versions and diagnostics status, and reveals `diagnostics.log` in Finder when logging is enabled
  and the target is a genuine regular file (`DiagnosticsLog.revealableFileURL`).

## [0.21.0] - 2026-12-07

Published release `v0.21.0`, build 37 (signed with Developer ID, Apple-notarized and stapled; `Recortia-0.21.0.dmg` SHA-256 `f9c23e31e25573b464f6e2d1179e26f8837326d8e50fbbd769df2b93be94e174`). Requires macOS 26 or later. Native AppKit menu-bar & window-management upgrade informed by clean-room lessons from `macshot`, `Snapzy`, and `Capso`. Not verified on this build: unlocked native GUI E2E (`scripts/e2e.sh`), physical multi-display/Space/fullscreen checks, macOS 26.0 hosts, and VoiceOver.

### Added
- **AppKit `NSStatusItem` (`StatusBarController`):** Replaced SwiftUI `MenuBarExtra` with a dedicated AppKit `NSStatusBar.system.statusItem` (`behavior = .removalAllowed`, `autosaveName`, bidirectional KVO sync with `showsMenuBarIcon` guarded by a synchronous revision token), using a screen-space `RunLoop.main` pop-up anchor designed to avoid attaching the menu to another Space's status-bar window (physical fullscreen Space qualification pending).
- **Close All Windows (`⌥⌘W`):** Added `AppCommand.closeAllWindows` to `File`, the menu-bar menu, and the Dock menu so all open windows (editors, Settings, Library, onboarding, scrolling review, About, and pins) close in one action while keeping Recortia alive in the menu bar when `keepsRunningInMenuBar` is on.
- **Custom Dock window menu (`applicationDockMenu`):** Right-clicking the Dock icon now lists every open or minimized switchable window for direct activation, alongside `Close All Windows`, `Capture Region`, `Open Library…`, and `Settings…`.
- **Cooperative focus return & App Nap exemption:** `AppPresence` records the previously active external app and yields activation back cooperatively (`NSApp.yieldActivation(to:)` + `activate()`) when the last window closes; `AppDelegate` holds `.userInitiatedAllowingIdleSystemSleep` for responsive global hotkeys while idle in the menu bar and observes `NSWorkspace.activeSpaceDidChangeNotification`.

### Fixed
- **File › Close (`⌘W`) for non-editor windows:** `EditorCommands` now enables `File › Close (⌘W)` for any `.closable` key window without a sheet (Settings, Library, Onboarding, About, Editors) instead of restricting `⌘W` to editors only.
- **Explicit non-termination guard:** Implemented `applicationShouldTerminateAfterLastWindowClosed(_:) -> false` in `AppDelegate` so closing all windows never terminates Recortia at the AppKit/SwiftUI scene boundary (optional quit when `keepsRunningInMenuBar` is off remains governed solely by `QuitAfterLastWindow`).

## [0.20.0] - 2026-12-07

Published release `v0.20.0`, build 36 (signed with Developer ID, Apple-notarized and stapled). Requires macOS 26 or later. Multi-track engineering overhaul integrating clean-room features (PR #73), CI acceleration (PR #71), interleaved 19-scenario Release `-O` performance hillclimb (PR #75), 4 new explicit Domain state machines with 10 TLA+ models and 27/27 `everystate conform` Swift trace checks (PR #74), six-phase security audit remediation (`SEC-43`, `SEC-44`, ACL/dirfd TOCTOU, `AppModel` library task lifecycle; [docs/specs/security-audit-2026-12-06/REPORT.md](docs/specs/security-audit-2026-12-06/REPORT.md)), and `gh-pages` site optimization (-66.7% wire bytes, `CLS = 0.0000`; PR #72). Full report: [docs/specs/distinguished-overhaul-2026-12/REPORT.md](docs/specs/distinguished-overhaul-2026-12/REPORT.md).

### Added
- **Clean-room imaging, capture, pin & library upgrades (PR #73):**
  - Opt-in `.paymentCard` (Luhn + issuer-prefix validated) and `.credential` (AWS, GitHub, Stripe, Slack, `sk-proj`/`sk-ant`, JWT, `Bearer`) detection in `SensitiveTextMatcher` while preserving `defaultCaptureKinds = [.email, .phone]` for FR-06 compatibility.
  - Document-scoped `Presentation.Background.blurredCapture` computed strictly from post-mask sanitized pixels (`RED-01` verified, excluded from `UserDefaults`).
  - Frozen-selection `S` edge-tightening (`BoundarySnap`) and `C` pixel hex color copy in `RegionOverlay`.
  - Hover-fade (`alpha = 0.08`) for locked click-through pins (`PinPanels`) with clean restore across leave, unlock, close, and capture suspend/restore.
  - Metadata-free multi-page PDF export from the opt-in sanitized Local Library (`LibraryPDFExporter`, `LibraryView`, `FilePanelPresenter`).
- **Explicit Domain state machines & runtime conformance (PR #74):**
  - Extracted `ClosedCaptureSlotStateMachine`, `QuickActionsStateMachine`, `CaptureFreezeStateMachine`, and `QuitAfterLastWindowStateMachine` into pure `Domain`, backed by 10 TLA+ models (`1,956,589` generated / `163,597` distinct states, `0` errors on both `everystate` and `TLC`) and 27/27 `everystate conform` Swift runtime trace checks (`scripts/verify-tla.py --conform`).

### Performance & CI
- **19-scenario Release `-O` hillclimb (PR #75, 19/19 SHA-256 exact match):** Cut `github_upload_payload_8m` by **-27.8% CPU / -10.1 MB RAM** (single-buffer LUT Base64), `export_jpeg_5k` by **-16.0% CPU** and `export_heic_5k` by **-14.5% CPU** (skip duplicate `AlphaScan` via `knownOpaque`), `export_auto_batch_5k` by **-9.7% CPU / -71.2 MB RAM**, `export_png_photo` by **-69.7 MB RAM (-35.6%)**, `export_png_5k` by **-57.1 MB RAM**, `render_effects_5k` by **-56.3 MB RAM** (direct 1:1 single-layer render), and `decode_png_5k` by **-5.1% CPU / -28.6 MB RAM** (uninitialized decode buffer + SIMD32 `Up` unfilter).
- **CI acceleration (PR #71):** Parallelized `ScrollCalibrationTests` (`79.7s -> 6.7s`, 11.8x faster), pooled `FileSinkVolumeTests` sparseimages (`61.3s -> 1.8s`, 33.3x faster), added SHA-pinned `actions/cache` for XcodeGen and SwiftPM checkouts, and fixed `scripts/verify-tla.py` `everystate` CLI flags.

### Security & Fixed
- **SEC-43 (`medium`):** Routed `LibraryStore.loadThumbnail` through `ImageDecoder.decode` and pinned `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` `openat` directory descriptors, rejecting non-PNG/JPEG formats, oversized dimensions, and malformed chunks fail-closed.
- **SEC-44 (`low`):** Scrubbed Quartz-injected `/Info` metadata (`/Producer`, `/CreationDate`, `/ModDate`) in `LibraryPDFExporter.renderPDF` and verified zero `/Info` keys in `LibraryPDFExporterTests`.
- **Library PDF staging & lifecycle hardening:** Delegated `LibraryPDFExporter.export` to `POSIXFileSystem.save` (pinned dirfd, `0700` ACL-cleared stage, `renameatx_np`, non-owner read-back), added `autoreleasepool` + 200 MP cumulative pixel cap, tracked `AppModel.archiveToLibraryIfEnabled` in `pendingAutomaticExports` and `automaticExportsInFlight` with post-await cancellation/close/masking/session checks, fixed spurious early-wakeup timer loops in `ClosedCaptureSlot` and `QuickActionsModel`, replaced unaligned SIMD `storeBytes` in `DirectPNGEncoder.encodeRGB24` with `memcpy`, hardened `.paymentCard` trailing punctuation lookahead (`rightEdge`), and validated `scripts/verify-tla.py` spec names.

## [0.19.0] - 2026-12-02

Tagged source release, build 35 (not notarized or published as a release DMG). Requires macOS 26 or later. Adds Scrunny feature parity (App Shell polish, Post & Framing composition, and Opt-In Sanitized Local Library per [ADR-015](docs/adr/0015-opt-in-local-library.md)), formal TLC verification of `LibraryLifecycle.tla` (`5/5` models, `71,697` states, `0` errors), fresh-context adversarial security review (`11/11` findings remediated), `gitleaks`/`trivy` static security scans, and `scripts/check.sh --unsigned` (`918/918` `pt-BR` strings).

### Added
- **App Shell Polish (FR-01, FR-14, ADR-007):** Added in-app Appearance override (`System / Light / Dark` via `NSApp.appearance`), opt-in `Always show in Dock` toggle (off by default, preserving `AppPresence` and quit-after-last-window semantics), and in-app Language picker (`Automatic / English / Português (Brasil)` via `AppleLanguages` with relaunch notice).
- **Post & Framing Composition (FR-13):** Added `4:3` aspect preset (`FramingAspect.landscape4x3`), `FramingPlacement` bleed presets (`Centered`, `Bleed Right/Left/Bottom/Top`) with content scale, document-scoped custom image backgrounds (`Presentation.Background.image`, bounded via `ImageDecoder` and excluded from `UserDefaults`), and single-render **Split Carousel** export (`2×`, `3×`, `4×` contiguous horizontal `ShareSnapshot` slices saved atomically via `FileSink`).
- **Opt-In Sanitized Local Library (ADR-015):** Added HMAC-sealed `keepsLocalLibrary` + `libraryFolderBookmark` preferences, plain-folder sanitized PNG storage (`LibraryStore` with `FileSink`, `O_NOFOLLOW | O_NONBLOCK` scans/thumbnails, Trash-first deletion via `FileManager.trashItem(at:resultingItemURL:)` with Undo restore, 7/30-day cleanup, and sanitized app-name subfolders), native `LibraryView` (`⌘0`, Grid/List, `⌘K` search), and pure-Domain `LibraryStateMachine` formally verified in TLA+ (`specs/tla/LibraryLifecycle.tla`, 1,069 states, 0 errors).

### Security & Hardening
- Closed `ExportEncoder.opaqueView` subimage provider-offset bug (`SEC-34` tight-packing guard + `ExportEncoder.redraw` materialization for carousel slices), `RenderEngine` background-image pixel-budget/dimension/masked-asset checks, and off-main `O_NOFOLLOW` thumbnail decoding following fresh-context adversarial review (11/11 findings remediated).

## [0.18.0] - 2026-12-01

Tagged source release, build 34: installed locally with Developer ID, not notarized or published. Requires macOS 26 or later. Multi-track engineering overhaul verified via interleaved Release A/B benchmarks (9/9 bit-exact SHA-256 matches), TLC model checking (70,628 generated / 11,589 distinct states, 0 errors), deterministic seeded property/fuzz tests, static security scans (`gitleaks`, `trivy`), and multi-round cross-model adversarial review (`gpt-6.2-sol` + `gpt-6.2-astra`; [docs/specs/overhaul-2026-12/REPORT.md](docs/specs/overhaul-2026-12/REPORT.md)).

### Performance

- **Single-pass validated PNG decoder (`DecodePNGDirect`):** Standard non-interlaced 8-bit sRGB PNGs (color types 2, 3 without `tRNS`, 6) inflate and unfilter once directly into canonical sRGB premultiplied RGBA8, cutting `decode_png_5k` by **−90.0% CPU (9.96× faster: `68.84 → 6.91 ms`)** and **−113.9 MB peak RAM (`431.4 → 317.5 MB`)** with bit-exact SHA-256 digests.
- **Direct PNG streaming (`DirectPNGEncoder`):** Streaming zlib output directly to PNG chunks with direct vImage stride on interface captures and vectorized `Up` filtering cuts `export_auto_batch_5k` by **−7.6% CPU / −132.9 MB peak RAM**, `export_png_5k` by **−60.1 MB peak RAM**, and `export_png_photo` by **−37.6 MB peak RAM** (all SHA-256 matched, preserving exact `AutomaticFormatRule` thresholds across macOS 26 and 27).
- **Framing shadow & scroll-stitching acceleration:** Excluding integer card interiors from rounded-card shadows (with bounded 4-corner background snapshots), copying integer-translated layers directly, fusing `ScrollFrame` luma/signatures, and vectorizing 4×4 NEON transpose + 4-way SIMD4 coarse search cut `render_effects_5k` by **−22.5% CPU / −37.5% wall**, `scroll_stitch_horizontal` by **−30.2% CPU**, `scroll_stitch_vertical` by **−20.6% CPU**, and `decode_jpeg_5k` by **−9.5% CPU**.
- **CI & script-gate acceleration:** Parallelized `scripts/tests-report.py --run-tests` (`250.24 → 102.75 s`, **2.44× faster**) and split `.github/workflows/ci.yml` into 5 parallel `xcode-27` jobs behind the required `check` aggregator, cutting hosted CI wall-clock from **18m 30s** to **8m 17s (−55.2%)**.

### Architecture, Formal Verification & Testing

- **Pure-`Domain` state machines & TLA+ specs:** Extracted `ImportSlotStateMachine`, `SettingsPrivacyStateMachine`, `ScrollSessionStateMachine`, `CaptureMaskExportStateMachine`, and `PinSlotStateMachine` into `Domain`, backed by 4 TLA+ specifications (`specs/tla/*.tla`) and fail-closed `scripts/verify-tla.py` (70,628 states checked, 0 errors).
- **Historical bug-to-property-test suite:** Added 22 deterministic `SplitMix64`-seeded property/fuzz tests across `DomainTests`, `ImagingTests`, `FeaturesTests`, and `MacPlatformTests` guarding `SEC-01`–`SEC-42`, `RED-01`–`RED-04`, and `G-01`–`G-11` ([docs/specs/overhaul-2026-12/property-tests-matrix.md](docs/specs/overhaul-2026-12/property-tests-matrix.md)).
- **Codebase simplification:** Removed −222 net LOC across 41 files (`FilePanelPresenter`, `EditorInspectorView`, `SettingsWindowController`, E2E helpers) and eliminated all remaining Swift 6 / `#StrictMemorySafety` compiler warnings.

### Security & Fixed

- **Strict uninitialized-raster confinement & gradient hardening:** Restricted `RenderRaster(uninitializedWidth:height:)` strictly to deterministic opaque `.solid` fills; zero-initialized gradients, translucent backgrounds, and all `CGContext.draw` fallbacks; propagated `CGGradient` errors via `RenderError`; normalized gradient angles modulo 360°; capped rounded-card shadow corner snapshots; and guarded huge finite layer translations against integer trap.
- **Import, PNG `PLTE`, Privacy & Observation hardening:** Made `ImportCoordinator.importImage` sample `Task.isCancelled` once for deterministic asset release; rejected duplicate, post-`IDAT`, bad-length, or grayscale `PLTE` chunks fail-closed in `DecodeContainerHeaders`; prevented generic `SettingsStore.update` from clearing `unverifiedPrivacyChoice`; observed `PinsModel.hasClickThroughPin` reactively; and hardened `scripts/verify-tla.py` with timeouts, fail-closed stat parsing, and commit/spec hashes.

## [0.17.0] - 2026-11-30

Source candidate, build 33: not yet tagged or published. Requires macOS 26 or later. Adds 11 cohesive editor, framing, capture, pin, and export capabilities (`G-01`–`G-11`, [docs/specs/reference-gap-2026-11/spec.md](docs/specs/reference-gap-2026-11/spec.md)) alongside a full six-phase security audit + cross-model adversarial review (`gpt-6.2-sol` + `gpt-6.2-astra`) closing 7 confirmed findings (`SEC-28`–`SEC-34`) and fully resolving the prior `v0.16.0` Automatic Pin upload-link block ([docs/specs/security-audit-2026-11-30/REPORT.md](docs/specs/security-audit-2026-11-30/REPORT.md)).

### Added

- **Background-matched cosmetic Erase (`G-02`):** New `Erase` tool (`E`, inside the Effects toolbar group, labeled cosmetic and never secure) interpolates surrounding sanitized perimeter pixels smoothly across the erased box (with a sanitized 4-corner average fallback for full-canvas erases).
- **Auto-Trim uniform margins (`G-03`):** `AutoCrop.trimmedRect` trims uniform outer margins from the sanitized base image in one undoable Crop step via **Format › Auto-Trim Margins**.
- **Smart Edge-to-Edge Pixel Ruler (`G-04`):** Clicking with the Ruler tool scans outward from the click point on the sanitized base raster to the nearest contrasting edges and overlays horizontal/vertical spans in image pixels (and points when capture scale is known).
- **Magnetic Canvas Alignment & Snapping Guides (`G-06`):** Moving or resizing annotations, shapes, layers, and callouts snaps to canvas edges, centerlines, and sibling edges/centers with transient alignment guides (hold ⌘ to bypass).
- **Smart Highlighter (`G-07`):** Highlighter strokes render with `CGBlendMode.multiply` to keep dark text readable, with an opt-in **Snap to Text** toggle aligning strokes to Vision-detected text lines (hiding securely masked regions).
- **Framing Alignment & Inner Mat Inset (`G-08`):** 9-position content alignment within aspect-locked canvases plus optional inner mat inset (adjustable width, automatic perimeter color matching on sanitized pixels, or custom color).
- **Numbered Step Style & Custom Start (`G-09`):** Filled and Outlined step badge styles plus custom start number (`1…999`) for new steps and **Renumber Steps**.
- **Pin Copy Link, Open in Editor & Zoom Presets + Keep Editor Window on Top (`G-10`, `G-11`):** Pinned screenshots gain **Open in Editor** (reopening sanitized pixels safely in a fresh editor), **50% / 100% / 200%** zoom presets, and a nonactivating **Copy Link** control for validated automatic GitHub upload URLs on passive pins; editor windows gain an opt-in **View › Keep Window on Top** toggle (off by default, preserving Space policy and window switchability).
- **Retina 2×→1× Export Downscale, Configurable Quick Actions Timeout & Tall-Capture Multi-Page Print (`G-11`):** Settings › Export adds **Downscale Retina captures to 1×** (synchronized with Output Preview); Settings › Capture adds **Quick Actions auto-dismiss** (`5 s`, `8 s`, `15 s`, or `Never (manual)`, still cleared on lock and sleep); `PrintSink` paginates tall scrolling captures vertically across pages while keeping normal captures single-page fit.

### Performance

- **Accelerate `vImage` Gaussian Box Blur (`G-01`):** Replaced the scalar/SIMD 1D box blur in `RenderEffects.blur` with `vImageBoxConvolve_ARGB8888`, achieving **2.01× faster CPU (−50.2%: `24.76 ms` → `12.33 ms`)** on 1600×900 3-pass blur in Release `-O` interleaved A/B testing with 100% determinism and ≤1 LSB difference vs the 1D reference.
- **Bounded ScreenCaptureKit Window-List Cache (`G-05`):** Added a 2-second monotonic TTL cache for `ScreenCaptureService.windows()` with generation-guarded invalidation on display changes, lock, sleep, and live captures (never used by `capture()`).

### Security & Fixed

- **Pin Reopen Privacy Epoch Guard (`SEC-28`):** `PinsModel.reopenSession` rechecks cancellation, `requestGeneration`, live pin identity, `privacyEpoch`, and `exportID` after async asset registration and releases the asset on any mismatch.
- **Unverified Preferences Automatic-Redaction Fail-Closed (`SEC-29`):** On `.unverifiedConsent`, `SettingsStore.autoRedactsSensitiveTextEffective` fails closed to enabled across capture, scroll, and import flows, and routine edits refuse to reseal the blob until the owner explicitly reviews automatic redaction or resets to defaults.
- **Automatic Pin Upload Receipt & Focus (`SEC-30`):** Resolves the prior `v0.16.0` `BLOCK`: upload-link alerts are suppressed strictly while a live thumbnail or live pin holds the validated URL (never from historical `pinCreated` after `Close All Pins`), and passive automatic pins use `.nonactivatingPanel` so clicking Copy Link never steals foreground focus.
- **Cache, Budget, Sleep & Subimage Hardening (`SEC-31`–`SEC-34`):** Guarded `ScreenCaptureService` cache writes with `cacheGeneration`; unified `RenderEngine.checkBudget` across outer and magnified `blur`/`pixelate`/`erase` transforms; dismissed Quick Actions on `.sleeping`; enforced exact tight packing and overflow-checked strides in `RenderRaster`/`EdgeRuler` (plus `.premultipliedLast` for `EdgeRuler` direct scans) and materialized owned canonical crops for off-origin `TextLineRegions` sub-crops.
- **2026-12-01 Audit Hardening (`SEC-35`–`SEC-42`):** Invalid or future-schema preferences with a stored seal fail closed on automatic masking and cannot be resealed; PNG `IEND` must be zero-length and trailing bytes are truncated before ImageIO; TIFF-only clipboards are rejected without materializing TIFF bytes; automatic scrolling rechecks its preference before and after each step; sleep cancels pending automatic exports; AX children and scrollbars verify their owner PID; the XcodeGen warm cache re-verifies the pinned archive and unpacked files; and release signing checks TeamIdentifier/Authority plus the DMG signature.

## [0.16.1] - 2026-11-28

Source candidate, build 32: not yet tagged or published. Requires macOS 26 or later. Combines a
15-hypothesis multi-layer performance hillclimb (verified via 19-scenario interleaved Release A/B
with 19/19 bit-identical SHA-256 digests; [docs/specs/performance-2026-11/results.md](docs/specs/performance-2026-11/results.md))
and a full six-phase security audit + four-round cross-model adversarial review closing 17 confirmed
vulnerabilities and 5 hardening items ([docs/specs/security-audit-2026-11/REPORT.md](docs/specs/security-audit-2026-11/REPORT.md)).
Final unsigned/signed gate, bilingual E2E, and physical desktop checks remain tracked in
[BACKLOG.json](BACKLOG.json).

### Performance

- **Render & effects (`H5`, `H6`, `H7`):** Zero-copy unmasked `RenderEngine.sanitizedLayerImages`,
  `memset_pattern4` fills, 64-bit opacity/bounds scans, `SIMD4<Int32>` blur/pixelate with bounded
  transparency layers, and $O(1)$ canonical byte sampling in `PixelSampler` cut `render_base_5k`
  by **−86.5% CPU / −154.8 MB RAM**, `render_base_5k_masked` by **−70.7% CPU / −42.2 MB RAM**,
  `render_effects_5k` by **−44.7% CPU / −90.3 MB RAM**, and `pixel_sample_5k` by **−55.5% CPU**.
- **Decode & direct PNG export (`H1`–`H4`):** Vectorized `zlib` PNG checksums and `memchr` JPEG
  scan checks, zero-copy/vImage `ImageDecoder.canonicalize` fast paths, zero-copy opaque exports,
  and a streaming 64-row `DirectPNGEncoder` (RGB24 + lossless color-type-3 palette for ≤256-color
  opaque screens) cut `decode_png_5k` by **−63.8% CPU**, `decode_jpeg_5k` by **−24.7% CPU**,
  `canonicalize_5k` by **−81.8% CPU**, `export_png_photo` by **−63.3% CPU / −19.8% bytes**,
  `export_png_5k` & `export_auto_5k` by **−21.6% bytes**, and 5K UI palette PNG size by **−52.8%**.
- **Interactive canvas & drag responsiveness (`H8`, `H9`):** Cached display-scaled base backing
  (`EditorCanvasBackingCache`, keyed by monotonic `renderSerial` + `privacyEpoch`), 16×16 pattern
  checkerboard (skipped under opaque bases), MainActor `TextLayoutMetrics`/curved-arrow memoization,
  and narrowed SwiftUI observation cut standalone 5K opaque redraws by **21.4×** (43.11 → 2.02 ms)
  and drag-tick Core Text work by **26.7×** (28.25 → 1.06 ms), while reducing `canvas_draw_5k` peak
  RAM by **−20.8 MB**.
- **Scrolling capture (`H10`):** Zero-copy `ScrollFrame`, `SIMD4<Float>` luma/signatures/bands/zero-alloc
  `changedCount`, 32×32 tiled raw-unaligned transpose, single-allocation `assemble()`, and GPU sRGB
  `SCStream` output cut `scroll_stitch_vertical` by **−65.1% CPU / −42.1 MB RAM** and
  `scroll_stitch_horizontal` by **−62.8% CPU / −24.9 MB RAM** with byte-identical stitch digests.
- **Auto-redaction, batch exports, capture & upload (`H11`–`H15`):** Process-cached Vision languages,
  tightly packed opaque tiles, exact constant-tile skipping, and linear byte regex pre-filters cut
  `scan_sensitive_5k_sparse` by **−32.3% CPU** with 100% region parity; identical-option automatic
  export snapshot reuse cuts `export_auto_batch_5k` by **−71.9% CPU / −68.1% wall**; direct Base64
  JSON framing + per-upload ephemeral `URLSession` reuse cuts `github_upload_payload_8m` by
  **−33.0% CPU / −76.0% wall / −11.1 MB RAM / −56.6 KB wire bloat**; single-IPC `SCShareableContent`
  and batched `CopySymbolicHotKeys` reduce capture and launch overhead.

### Security & Fixed

- **Import hardening (`SEC-02`, `SEC-16`):** Enforced an explicit PNG chunk allowlist, 4 MiB
  streaming zlib `iCCP` decompression bound, fail-closed unknown critical chunks, non-IDAT chunk cap
  (1,024), and `ImportLimits.maxSide = 32_768` (closing `THREAT_MODEL.md:110`).
- **Preferences seal integrity (`SEC-01`, `SEC-14`, `SEC-18`):** Extended HMAC consent sealing to
  `snapsToInterfaceElements`, `writesDiagnosticsFile`, and non-automatic `githubUpload`; added
  `hasActiveSeal` detection so tampering, stripping the seal, or deleting the preferences blob
  surfaces `.unverifiedConsent`; logged unexpected Keychain `SecItemDelete` errors.
- **File, drag-out & export container boundaries (`SEC-04`, `SEC-05`, `SEC-06`, `SEC-09`, `SEC-22`):**
  Verified `FileSink` staging directories are `0700` and empty before and after ACL clearing and
  reported non-`ENOENT` `unlinkat` leftovers; routed `DragOutProvider` through `FileSink` and
  preserved late `.leftover(name:)` errors past drag-chip dismissal; disabled `allowsCutCopyPaste`
  on preview `NSImageView`s; enforced exact 14-byte thumbnail-free JPEG JFIF APP0 and rejected HEIC
  `auxC` / non-empty `infe` `item_name` / mismatched `iinf` counts.
- **GitHub upload & lock/sleep lifecycle (`SEC-03`, `SEC-07`, `SEC-21`, adversarial review):**
  Required `repository.private && repository.visibility == "private"` (rejecting GHE `internal`
  repos); forwarded caller cancellation to `uploadTask`; subscribed to `com.apple.screenIsLocked`
  with `.deliverImmediately`; cancelled tracked pending automatic exports, OCR, and Quick Actions on
  lock (and scrolling + OCR on sleep) while preserving ADR-006 post-PUT `.completionUnknown` and
  validated confirmed-link alerts (`"OK"` Return default, explicit `"Open Link"` second button) and
  ordinary Automatic Pin foreground focus.
- **AX, QR/links, capture, scrolling, updater & release scripts (`SEC-08`, `SEC-10`, `SEC-11`, `SEC-12`, `SEC-13`, `SEC-15`, `SEC-17`, `SEC-19`, `SEC-20`):**
  Moved `LiveAutoScroll.isAtEnd` AX walk `@concurrent` with 50 ms/250 ms timeouts, live trust and
  bound `ownerPID` checks, and capped AX child iteration; rejected percent-encoded/non-ASCII hosts
  across `QRPayloadClassifier`, `ExternalLinkPolicy`, and inspector display; looped monotonic freeze
  expiry and bounded `drainingRead`; stopped `autoScroller` on pause and guarded pause/resume epochs;
  validated Sparkle `displayVersionString`; stored and cancelled OCR/QR tasks; clipped magnifier
  sources to `content` identically in preview and export; hardened `release.sh`, `check.sh`, and
  `e2e.sh` tag/ancestry/signature/SwiftPM-lock checks; fixed blur scratch budget accounting and
  eliminated `ScrollFrame.transposeRaw` typed-pointer UB.

## [0.16.0] - 2026-11-24

Build 31, including the Program 2026-11 follow-on trains. Published as a Developer ID signed and
notarized DMG (`Recortia-0.16.0.dmg`, SHA-256 `9c3e412fa93ef97389a23de359da9ccfc0f2d53899c824b78a1c4bd41ba8923d`). It requires macOS 26 or later. Not verified
on this build: macOS 26.0 itself (the build Mac runs 27.3), VoiceOver, physical Spaces and
permission checks, and the native end-to-end suite on the exact release commit.
[BACKLOG.json](BACKLOG.json) records qualification and open checks.

### Added

- Quick actions after a capture (Settings › Capture › After a capture): a thumbnail with Copy,
  Save, drag, Pin, Open in Editor, Dismiss and, when this capture was uploaded, Copy Link. The
  capture's automatic exports run first; dismissing the thumbnail or leaving it for 8 seconds
  discards the capture. With automatic masking on, captures still open in the editor.
- Preview opens a larger view of the current capture from the thumbnail. Closing the preview
  keeps the thumbnail available until it expires.
- Save Optimized Copy shows the exact format and size before saving the current capture as
  PNG or JPEG. Copy Text recognizes text from the current capture on this Mac.
- Settings › Capture › After a capture can pin still captures without taking keyboard focus.
- The Image inspector can save reusable framing recipes and apply an inset border or text watermark.
- Press F during region selection to freeze the display for precise selection and pixel
  inspection. Press F again to resume live selection.
- Automatic masking of e-mail addresses and phone numbers now also covers scrolling captures and
  images opened as new documents (Open, Open With, a drop on the app, Paste Image). Images added
  as a layer to an open editor are not scanned.
- An Automatic export format that saves a JPEG when it is much smaller than the PNG, and a PNG
  otherwise. Copy Image stays PNG.
- HEIC as a save format where this Mac can encode it, and File › Print… for the sanitized image.
- Horizontal scrolling capture, chosen in the scrolling HUD.
- A primary language for text recognition.
- A solid background colour for window captures, editable afterwards in the Image inspector.
- Zoom with a mouse scroll wheel, with a reverse-direction option. Trackpad scrolling always
  scrolls.
- An option to hide the menu-bar icon; opening Recortia again shows Settings.
- Editor commands in the menu bar, including single-letter tool shortcuts in the Tools menu.
- Region selection snaps to windows and interface elements, nudges with the arrow keys, and can
  keep an aspect ratio.
- Pins can stay on top or let clicks pass through, and Unlock All Pins restores them.
- Text Only redaction covers just the recognized lines inside a rectangle.
- Colour tools: copy a sampled colour in several formats, sample the darkest pixel, and read the
  WCAG contrast of two colours.
- Framing aspect presets, balance, swatches and a default framing for new captures.
- Rotate, flip and crop presets in the Image menu.
- Arrowhead styles and freehand smoothing.
- File › Reopen Closed Capture (⇧⌘T) brings back the last closed editor's capture for 10 minutes,
  in memory only. A capture whose automatic masking is pending or failed is never kept.
- An optional local diagnostics file (Settings › Privacy, off by default) that records typed
  events without text, paths or error messages; Recortia never sends it anywhere.
- Check for Updates…, available only in builds signed with the update key; automatic checks are
  opt-in and Recortia never installs an update without the person choosing it. Built with Sparkle
  2.10.1 (MIT).

### Changed

- Refreshed onboarding (five pages), Settings, the scrolling review, pins, the window chooser,
  the countdown and the drag chip, each with one primary action.
- Failures about an open editor appear as a sheet on that editor; asking to discard a scrolling
  capture is a sheet on its review window.
- The Replace question names the file it would replace, and only that file is replaced.

### Fixed

- The editor keeps the automatic masking count visible even if an earlier notice expires.

- Rounded and monospaced text could fail to render under heavy load because a shared system font
  cache returned nothing while another thread released fonts. Those fonts now come from Core Text.
- The Replace Existing File question is translated into Portuguese.
- Automatic scrolling capture no longer aborts when a canceled settle check returns after a new
  frame, keeps reading frames across Pause/Resume during end-of-page checks, and enforces its
  duration limit against monotonic uptime.
- Open and Save file panels consistently follow the active Space and restore Dock presence
  through `FilePanelPresenter`, and non-activating pins update observed window presence right
  away.
- Saving over files on non-owner mounts (such as exFAT/FAT32 or shared folders) no longer fails
  on staged-file permissions, and long export filenames truncate safely within UTF-8 byte limits.
- Deleting the optional diagnostics file now removes both active and rotated log files even when
  removing one fails.
- Scheduled update checks now re-check Recortia's preference live on each trigger instead of
  relying on a cached startup state.
- Automatic export filename resolution preserves non-image dot suffixes (such as `report.v2`)
  instead of stripping them as file extensions.

## [0.15.0] - 2026-11-20

Source candidate, build 29: not tagged or published. It requires macOS 26 or later. Not verified on
this build: macOS 26.0 itself (the test Mac runs 27.3), VoiceOver (including opening Position and Size) and Full Keyboard Access on the
regrouped toolbar, physical keyboard, Spaces and permission checks, and recognition recall on real
screens.

### Added

- Optional masking of e-mail addresses and phone numbers in new captures (Settings › Privacy ›
  Redaction, off by default). Recognition runs on this Mac; the masks are ordinary secure masks you
  can review and delete. It cannot find every address or number. If recognition fails, is
  cancelled or runs out of time, the capture opens unmasked with a notice and its automatic copy,
  save and upload are skipped. The patterns follow Fosco by Gabriel Buzzi (MIT).
- Open PNG and JPEG files in Recortia from Finder, the Dock icon or `open -a`.
- A filename template for saved files, with `{date}`, `{time}` and `{counter}` placeholders.
- An optional sound when a capture completes.
- Move a selected object up or down one place in its stack, in one undo step.

### Changed

- Recortia now requires macOS 26. macOS 15 is no longer supported.
- The editor uses the system sidebar and inspector containers, and every toolbar item stays
  visible at the smallest window width.
- Output Preview is read-only: background, padding, corners and shadow stay editable there, but
  objects cannot be moved or resized.
- Moving or resizing an object never moves a secure mask or uncovers what it hides.

### Fixed

- Saving checks the chosen folder by identity rather than by name, writes to a staging file and
  publishes only that file, reads it back, and keeps a replaced file owner-only when it belonged to
  someone else.
- GitHub upload checks consent immediately before the request leaves, builds the link it shows
  from the upload itself, and limits the size of a pasted token.

## [0.14.0] - 2026-11-11

Build 28. Notarized and published as
[v0.14.0](https://github.com/mneves75/recortia/releases/tag/v0.14.0). Not verified on this build:
the window toolbar on macOS 15 and 26 (no such host), VoiceOver and Full Keyboard Access on the
new toolbar, menu buttons, style tiles and color swatches, and physical keyboard, Spaces and
permission checks.

### Added

- The editor's inspector has two tabs. Format shows the selected objects or the active tool:
  position and size, only the style controls those kinds use, arrow shape, text style tiles,
  redaction and pixel tools. Image holds size and crop, Framing (background, padding, corners,
  shadow), added images, and text and QR recognition. It follows your selection and tool until you
  pick a tab yourself.
- Tools and export actions are in the editor window's toolbar. Blur, pixelate, spotlight and
  magnifier are under an Effects menu, and loupe, ruler and color picker under Measure; the menu
  button shows the active tool. Every item fits at the editor's minimum width.
- End-to-end scenarios for the inspector tabs and the toolbar in English and Portuguese, and a
  check that every app surface renders dark in dark appearance and light in light appearance.

### Changed

- The cosmetic-effect warning for blur and pixelate stays visible above both inspector tabs.
- Settings has seven panes, each as tall as its content: Pins is a section of General and
  Scrolling Capture a section of Capture. No setting or default changed. The scrolling permission
  message points to Settings › Capture.
- The feature tour shows one line per item and opens at a fixed size at which no page scrolls in
  either language.
- Every window, panel and the menu were checked in dark appearance. The editor's transparency
  checkerboard follows the appearance on screen; exported and pinned images are unchanged.
- The window chooser's list is as tall as its rows, up to a limit, and the scrolling-capture
  controls no longer reserve an empty title band. Both open centred.
- A failed automatic export in the editor now says that an automatic step failed instead of
  repeating the manual-save message, and import errors use one wording in the editor and in alerts.
- Unused code was removed and module interfaces narrowed; the superseded planning document
  `docs/handoff/COMPLETE_HANDOFF.md` was removed.
- Agent instructions: `CLAUDE.md` imports `AGENTS.md` on its own line. A new
  `.claude/settings.json` denies TCC resets, SIP and Gatekeeper changes, system hotkey writes and
  edits to `tests.json`, asks before releases, tags, notarization, `asc` and `git stash`, and runs
  `./init.sh check --unsigned` at Stop when the tree changed.

### Fixed

- Confirming Discard in the scrolling review now behaves like its close button: with "Keep
  running in the menu bar" off, discarding the last window quits Recortia.
- An automatic-export failure alert no longer says "Nothing was exported" when an earlier step of
  the same capture succeeded.
- Automatic copy, save and upload use the settings in effect when the capture completed: turning
  automatic save or upload on, or changing the folder, while a capture is being exported no longer
  adds steps or redirects the save. Each step still runs only while it is allowed.
- The saved-color "+" and "−" buttons show their names as tooltips, as the other inspector
  actions do.
- Overwriting a saved file keeps its explicit access control list, and a refused overwrite no
  longer leaves a temporary file behind.
- Saving a new image to an exFAT or FAT32 drive no longer fails. Those volumes refuse the
  exclusive rename every new save ended with; Recortia now claims the name first and renames over
  its own claim. A name that is already taken is still never replaced.
- While a file is being saved, its temporary copy is readable only by its owner and does not take
  the folder's inherited access entries; permissions and access lists are applied to that file
  itself, and the save is refused if the temporary file was swapped for another file or a link.

## [0.13.0] - 2026-11-01

Build 27. Published as `v0.13.0`, a notarized DMG on GitHub Releases. It is the first release
published after 0.12.4, so it also ships the changes in the unpublished 0.12.5–0.12.7 sections
below.

### Added

- Settings › General › "Keep running in the menu bar after the last window closes", on by
  default. Turned off, closing the last window quits Recortia, after any automatic save in
  progress has finished and reported its result; Quit still asks about unexported edits.
- Settings › Export can remove the save folder, which also turns automatic saving off and leaves
  the editor's Save to Preferred Folder without a destination.

### Changed

- Turning automatic saving on without a reachable folder now asks for one first, and cancelling
  leaves it off. Automatic saving is never on without a folder, including in older settings.
- An unavailable automatic-save folder stays chosen, and Settings says that saves fail until you
  choose another one.
- The reviewed toolchain is the stable Xcode 27.2 (27B52).

## [0.12.7] - 2026-10-28

Build 26. A source candidate: untagged, not notarized, not published. It is installed on the
maintainer's Mac as a signed local Developer ID build (see `BACKLOG.json`
`candidate_local_installation_0_12_7`).

### Fixed

- The editor no longer rebuilds the object list on every observed change. The canvas asks for that
  list whenever the document, selection, tool, zoom, draft, inspector or recognition state moves,
  and a text item's frame is a full Core Text layout, so drawing or dragging on an annotated image
  laid the same text out again per pointer event. The list is now memoised against the document
  revision, which moves in one place, and selection, tool, zoom and an in-flight draft no longer
  resolve anything.

  Measured as call counts, not as wall-clock time: the regression test drives a selection change, a
  tool change, a zoom and a draft gesture and asserts zero extra geometry resolutions, then commits
  the rectangle and asserts the list does change. Timing on this host would prove nothing, because
  the toolchain is Apple's release candidate.

## [0.12.6] - 2026-10-28

Build 25. Documentation and verification only: there is no user-facing change in this build, so the
honest semver reading is that only the build number moved. It is a source candidate, untagged, not
notarized, not published, and not installed.

### Added

- `docs/specs/release-review-0.12.5/xcode-security-settings.md`, the audit of this project's Xcode
  security settings against the Skills collection: which settings are already at their strictest,
  which are out of scope because the repository is pure Swift, and the exact conditions the deferred
  Enhanced Security adoption has to meet.
- `docs/specs/release-review-0.12.5/plants.md`, every planted revert with its own output, so the
  controls behind the 0.12.5 instruments are checkable from the repository.

### Fixed

- Nothing in the product. The 0.12.5 qualification is complete: the full bilingual end-to-end suite
  passes 50/50 per language, including the two scenarios that had failed while the console was
  locked.

## [0.12.5] - 2026-10-28

Build 24. Tagged `v0.12.5-beta1` as a pre-release marker: not notarized, no disk image, no
release, no cask change, and nothing published. It is installed on the maintainer's Mac as a signed
local Developer ID build (see `BACKLOG.json` `candidate_local_installation_0_12_5`). Physical
keyboard, Spaces, permission and VoiceOver checks of this build were not run.

### Added

- An appearance control in the end-to-end runner. It renders the scrolling review twice, with and
  without seam markers, and requires one band per seam spanning at least 80% of the preview, with
  every band keeping at least 3:1 contrast against the page under it: light and dark appearance over
  dark, light and mid-grey content. Until now every scenario rendered in light appearance, so a mark
  that disappeared on dark content had no test at all.
- `./init.sh` resolves the installed toolchain against `TOOLCHAIN.json` and runs an existing suite,
  so a gate cannot run under an unreviewed Xcode by accident.
- `tests.json` records the gate inventory and the last local evidence for each suite. It is written
  by `scripts/tests-report.py`; `--check` verifies the recorded inventory and statuses against the
  evidence on disk, and fails when a gate loses its test or when a test script is named by no gate.

### Fixed

- Seam markers in the scrolling review are visible on any page. They were drawn in one colour,
  which measured 1.06–1.08:1 against the dark and light pages where it vanished. They are now a
  keyline (white under-stroke, black core): measured 19.17:1 on a dark page, 19.60:1 on a light
  page and 5.32:1 on mid grey, in both appearances, and independent of the accent colour.
- A pin's image is now an accessibility element, so VoiceOver reads "Pinned screenshot" instead of
  ignoring a label applied to a decorative image.
- The review window can be closed. Closing it, pressing Escape and choosing Discard all ask once
  before throwing away an assembled scrolling capture; previously Escape destroyed it silently and
  the window had no close button.
- "Remove destination and token" is a destructive action behind a confirmation, because the token
  cannot be recovered from the app.
- The save-folder row truncates a long or localized folder name and keeps the change button on the
  trailing edge.

### Changed

- The end-to-end watchdog stops a run after 180 seconds without runner output instead of 300
  seconds of wall-clock time. The old ceiling killed a run that was still passing scenarios;
  `ocr-qr` alone takes 76 seconds.
- `TOOLCHAIN.json` records Xcode 27.2 (27B48), Apple's release candidate, as the development
  toolchain. The stable baseline stays 27.0 (27A266a) and is no longer installed here, so
  stable-toolchain and release qualification remain blocked. `scripts/test-doctor.py` derives those
  pins from the record instead of copying them.
- The end-to-end isolation scan also covers `UserDefaults(suiteName:)` and
  `NSPasteboard(name: .general)`; its defaults-domain guard test now reads executable lines, so a
  guard quoted in a comment no longer satisfies it.

### Removed

- A duplicated release-entitlement test, and two parameter rows a pins test named but never ran.

## [0.12.4] - 2026-10-19

Build 23. Closes the two Low findings and the test gap recorded by the 0.12.2 security review.
Physical keyboard, Spaces and permission checks of this build were not run.

### Fixed

- The release check that guards the signed app's entitlements now requires the exact reviewed
  set instead of only rejecting `get-task-allow`.
- The end-to-end harness injects a recording automatic scroller, so a test run can no longer
  scroll a window on the host Mac.

### Changed

- The automatic-export test also covers turning automatic saving off while a save is rendering.

## [0.12.3] - 2026-10-18

Build 22. Fixes the four open items from the 0.12.2 security review. Physical keyboard, Spaces
and permission checks of this build were not run.

### Fixed

- Automatic copy and save check their setting again just before writing: turning either off, or
  changing the save folder, while a capture is still being prepared now stops that write.
- Replacing an existing file keeps its permissions, so a file readable only by you stays that
  way; the new content is also written owner-only until it replaces the old file.
- The release check that keeps test-only code out of published builds now also scans universal
  binaries with 64-bit offsets.
- The end-to-end runner refuses to record its evidence when the source changed during the build.

## [0.12.2-beta1] - 2026-10-16

Build 21, on Homebrew and GitHub. First published as a pre-release; re-published on 2026-10-16
on the squashed history with the same notarized disk image. Physical keyboard, Spaces and
permission checks of this build were not run.

### Added

- Curved arrows: drag the bend handle or type Bend X/Y, and switch an arrow between Curved and
  Straight. Exports keep connected heads and stroke opacity.
- A straight-line tool (shortcut D) with editable endpoints and no arrowheads.
- Seven text appearances: standard, rounded, monospaced, outlined, boxed, rounded box and
  monospaced box. Boxed text has a background color with Reset to automatic white, and native
  text input shows the appearance while you type.
- Saved annotation colors: one palette of up to 12 colors shared by every editor, with Save,
  Apply and Remove.
- The color picker samples 1×1, 3×3 or 5×5 pixels; area samples average the sanitized preview.
- A skippable seven-page first-run tour in English and Portuguese. **Feature Tour** in the
  menu-bar menu replays it without resetting preferences, shortcuts or first-run completion.

### Changed

- Every editor window opens at one size: the last size you resized an editor to, or 1100×720,
  kept within the screen. Before, each capture's size set the window size.
- Onboarding explains that automatic exports happen before redaction and later edits, which
  cannot recall copies already made.
- The automated tests keep only checks that fail when a break matters to a user, to data or to
  security: 779 test functions became 553
  ([record](docs/specs/test-reduction/README.md)).

### Fixed

- An image import or keyboard nudge that lands during a drag is kept; the drag settles first
  and each becomes its own Undo step.
- Committing text, importing an image, applying a saved color and editor commands (nudge,
  delete, duplicate, arrange, crop, renumber, composition) close a pending color adjustment
  first, so Undo restores each step separately.
- Automatic scrolling sends scroll events only to the window bound at capture start, even when a
  floating window covers it. Stop during startup halts capture, and Resume after Stop no longer
  scrolls while the final frame settles.
- Secure masks refuse layers whose geometry cannot be mapped instead of skipping them.
  Scrolling capture counts the matcher's working memory against its limit.
- Closing an editor cancels its own export, upload or automatic batch, so other editors are no
  longer told the exporter is busy.
- Wrapped text paints every line after resizing and zooming; the zoomed canvas and its text
  fields stay inside the viewport.
- A text layout failure clears the partial canvas and reports an error; exports fail with the
  same error instead of producing a partial image.
- Rounded and monospaced fonts are retried when macOS briefly returns no font. This mitigates
  the failure; its cause is not established.
- `scripts/release.sh` refuses an existing output directory instead of deleting a retained
  archive. `scripts/e2e.sh` records build provenance, and `--no-build` refuses a binary that does
  not match it. The project freshness check fails when XcodeGen is missing.

## [0.11.0] - 2026-10-08

Build 18. The physical window-switcher, ⌘Tab and fullscreen-Space checks of this
build were not run.

### Added

- Pins can be copied (⌘C) and dragged out. Both export the pinned image as the editor's 1×
  export would, without metadata. Closing a pin, or a redaction that removes it, cancels an
  undelivered drag. Adopted from [Tendedero](https://github.com/alejandrobujan/tendedero)'s
  click-to-copy and drag-to-share.
- Recortia appears in ⌘Tab and the Dock while one of its windows is open, including a minimized
  one. Clicking the Dock icon restores a minimized window. The app menu has Settings… (⌘,).

### Changed

- Pins are ordinary windows, so window switchers such as AltTab (⌥Tab) list them. They no longer
  float above other windows; ⌥Tab, ⌘Tab or Bring Pins Forward brings them back.

### Fixed

- Opening Recortia from Finder, Spotlight or the Dock shows Settings (onboarding on the first
  run) instead of only adding its menu-bar icon. "Open at login" still starts silently once
  onboarding is complete.

### Known limitations

- On the build Mac, first opening the editor took 229–640 ms and Settings 105–248 ms, over the
  50 ms budget (PERF-02).

## [0.10.2] - 2026-10-03

Build 16; the same source shipped first as 0.10.2-beta1.

### Fixed

- Settings opens on the Space you are using, including another app's fullscreen Space. 0.10.1
  said this was fixed, but its Settings window could still switch you to a desktop Space.
  Settings is now Recortia's own window with the same tabs.

## [0.10.1] - 2026-10-03

Build 14; the same source shipped first as 0.10.1-beta1. Includes the untagged 0.9.1 and 0.10.0
candidates.

### Added

- Optional automatic upload of still captures to a private GitHub repository you configure, with
  a separate opt-in, a token kept in the Keychain, sanitized exports, an 8 MiB limit, redirect
  refusal and honest reporting when completion is uncertain.

### Changed

- Every window Recortia shows follows the Space you are on, including another app's fullscreen
  Space; capture panels, HUDs and pins appear on every Space. The editor can no longer enter its
  own fullscreen Space.
- The editor and the scrolling review open on the display you captured; HUDs, the drag chip and
  new pins open on the display under the pointer.
- Release builds notarize and staple the app before building the disk image, and scan every
  binary for test-only code.

### Fixed

- Starting a capture hides Recortia's open windows during selection and restores them
  afterwards without closing documents or taking focus. Still and scrolling captures cannot
  overlap.
- Region capture from a shortcut no longer activates Recortia or brings another desktop forward.
- Quitting asks before discarding edits that were never exported.
- A display that changes between selection and capture stops the capture with a clear message.
- Canceling automatic copy cancels the rest of the batch, including save and upload. Skipped or
  failed automatic exports are reported in the editor instead of an alert, and editor notices
  are announced to VoiceOver.
- Dismissing the capture menu (⇧⌘5) returns keyboard focus to the app you were using.
- A large pin is sized for the display it opens on.
- Imports share one read slot across documents and layers; overlapping requests are refused
  before any bytes are read. Dropping an image works after the drag pasteboard is cleared.
- Holding Space no longer leaves the canvas stuck in pan mode after focus changes.
- Changing the GitHub destination removes the previous token, and revoking or resetting upload
  permanently invalidates pending upload consent.
- A renamed or moved save folder keeps working.
- Scrolling capture checks its memory budget before each frame, no longer counts frames whose
  colors change as a stopped page, and stops when its window, the foreground app or the display
  changes; automatic scrolling refuses to start when a third app
  has focus.
- An empty or off-canvas crop is refused instead of exporting the whole canvas; crop bounds keep
  every selected pixel.
- Escape cancels move, resize and numbered-step gestures; the countdown accepts a click.
- Shortcuts held by macOS are rechecked with backoff, and changing shortcuts never briefly
  registers one macOS still owns.
- Editing an image's height resizes it proportionally.

### Security

- Ordinary edits invalidate recognized text and QR results, so stale text and links cannot be
  copied or opened.
- Privacy changes discard the old preview immediately, even when the new render fails.
- Capture dimensions are bounded before ScreenCaptureKit allocates surfaces.
- Automatic scrolling checks the target window and the window under the pointer before each
  event. Stopping screen sharing through macOS cancels the scrolling session and discards the
  stitch.
- Saving never replaces an existing file without explicit consent.
- Pixel tools reject coordinates outside the integer range and clamp extreme loupe radii instead
  of crashing.
- Release checks parse the actual Keychain access-group entitlement and reject debug
  entitlements.
- The app bundle includes Recortia's MIT license and the KeyboardShortcuts notice, verified by the
  release pipeline.

## [0.9.0-beta5] - 2026-09-27

The first public betas, 0.9.0-beta1 (2026-09-26) through 0.9.0-beta5 (2026-09-27). The v1 scope
(SPEC.md FR-01…FR-14) is implemented; hardware and manual validation was still in progress.

### Added

- Menu-bar app with onboarding, native Settings and global shortcuts. The defaults match the
  macOS Screenshot app: ⇧⌘3 display, ⇧⌘4 region (Space picks a window) and ⇧⌘5 the capture menu.
  Recortia never changes the macOS shortcuts; while macOS holds one, Recortia holds its own and
  says how to free it. Upgrading keeps your current shortcuts; Restore Defaults in Settings ›
  Shortcuts applies the defaults, and a default you clear stays cleared.
- Region, display, window, delayed and repeat-last-region capture through ScreenCaptureKit, with
  Recortia excluded and regions kept on one display.
- Bounded PNG/JPEG import from file, paste and drop (64 MiB and 40 MP limits).
- Editor with text, arrows, rectangles, ellipses, freehand, highlighter and numbered steps;
  selection, move, resize, duplicate, z-order, nudging, crop, resize, zoom, pan and grouped undo.
- Secure solid redaction applied to source pixels before any resampling or effect; blur and
  pixelate labeled cosmetic.
- One sanitizing export pipeline: fresh PNG/JPEG encoding with a metadata allowlist, single-PNG
  clipboard, atomic saves and a drag-out chip.
- On-device OCR (English, Portuguese) and QR decoding that treats payloads as untrusted and opens
  only http/https links on click.
- Up to five pins, closed when their source's redactions change.
- Manual scrolling capture that pauses on ambiguity, and opt-in automatic scrolling that stops on
  any focus or target change.
- Loupe, ruler and sRGB color picker; multi-image composition, background, padding, corners,
  shadow, spotlight and magnifier callouts.
- English and Brazilian Portuguese.

### Fixed

- Automatic scrolling that stops because the page stopped moving is labeled partial unless the
  page reports its end; pausing during a stitch no longer stops collection for good.
- Scrolling capture stitches content between static margins with bounded matching memory.
- Undo memory counts replaced strokes and text, and releases unreachable images.
- QR codes in Kanji mode or another ECI character set are decoded.
- Escape cancels a delayed capture; pin opacity reveals what is behind the pin.
- Settings says when automatic copy, save or scrolling was turned off because their saved
  settings could not be verified.
- The drag-out chip is translated, and the localization gate fails on any untranslated string.

### Security

- Secure masks apply before blur, pixelate and scaling, and a mask over a magnifier hides it, so
  nothing near a mask can carry hints of what it hides.
- A drag-out counts as delivered only after the receiving app writes the file; any change,
  cancellation or close before then revokes it.
- Automatic copy, save, the save folder and automatic scrolling are honored only from
  preferences Recortia sealed itself, with the seal key in the data-protection keychain.
  Automatic export settings from beta1 and beta2 must be turned on again once.
- Capture excludes Recortia as an application and fails instead of running when it cannot.
- Imports refuse symlinks, malformed PNG chunks, multiple JPEG frames and excessive scans.
- QR links show their full host; links carrying credentials are refused.
- The end-to-end runner builds only in a separate target, so the shipped app contains neither it
  nor its fixtures. CI resolves packages only from `Package.resolved`.

### Known limitations

- Automatic scrolling scrolls downward only.
- No in-app updater; update with Homebrew or a new DMG.
