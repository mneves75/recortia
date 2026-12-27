# Acceptance tests and release gates

## Performance and color copying (0.26.0)

[Decision log](docs/specs/performance-0.26/decision.tsv) compares 7a22bc5 with the
candidate on an Apple M5, Xcode 27.3 (27C47), macOS 27.3. Use synthetic inputs only.

- Run `RECORTIA_LIBRARY_BENCH=1 swift test --package-path Packages/RecortiaKit --filter 'libraryThumbnail|compactPalettePNG|packedPaletteRows|directBase64PayloadAvoidsSlashEscaping'`.
  Check 20 warm thumbnail hits, retry after decoding fails, FIFO eviction after 48 ready images,
  replacement, and disconnection. No thumbnail is saved to a second file.
- The 1440 × 900 single-, two- and eight-color band fixtures went from 1365/2277/2929
  to 266/749/2170 PNG bytes. Including Base64 padding and the 46-byte JSON envelope,
  the three PUT bodies total 4390 bytes, down from 8902 (50.7%). This excludes metadata
  requests, headers, responses and transport overhead. Photos may show no improvement.
- For timing, compile both encoder versions with `swiftc -O`, alternate order for 21 pairs
  per image, and take each median. Use 25-row horizontal bands as in `compactPalettePNG`.
  For 64/256/257 colors use index `(x / 24 + y * 17) % colors` encoded as
  `[(index * 71) % 256, index / 256, 27, 255]`. Exclude image construction.
  The opt-in package test instead prints a nine-run median for the current build.
- Run `python3 scripts/verify-tla.py` and `scripts/test-packages.sh`.
  The thumbnail model checks three identities and two slots, with nondeterministic
  eviction. It covers late completion after retirement, single ownership and capacity.
  The Swift lifecycle tests separately check the real cache. The 51 conformance traces
  exercise other machines.
- Run `./init.sh e2e --lang all --unsigned --only colour-tools,library` with the shared lock.
  Check a stable Copy frame from HEX to AppKit, the whole sample-size menu label in
  English and Portuguese, grid and list, light and dark. The app has no web routes.

## Library and PNG performance (0.25.0)

- Run `RECORTIA_LIBRARY_BENCH=1 swift test --package-path Packages/RecortiaKit --filter libraryReadBenchmark`.
  Compare the median of five batches of 100 reads with the same build configuration.
  The timer excludes file creation, scan, search entry and selection changes.
- `librarySelectionTransitions` crosses eight selection masks with four folders and four searches.
  It also checks the output order.
- `compactPalettePNG` bounds encoded bytes for three synthetic banded images. Keep randomized
  pixel round trips green. Count the GitHub JSON body as 46 + 4 × ceil(PNG bytes / 3).
  This excludes transport headers, repository checks and responses.

## Library refresh (ADR-015, 0.24.2)

Run `swift test --package-path Packages/RecortiaKit --filter 'libraryRefreshIdentity|libraryRootTransition'`
and `./init.sh e2e --lang all --only library --unsigned`.

- Select a synthetic capture and refresh. Its row stays selected. Atomically replace it with a
  different file of equal length at the same path and refresh. The replacement is unselected.
- Choose a missing folder. Show the read error with no previous rows, search or folder filter.
- Trash a synthetic item and make its root unavailable. Keep Undo for a retry.
  Disconnect or replace the folder at the same path. Verify both Refresh and direct Undo
  discard the old history and leave the replacement empty. Restore the fixture to the original
  temporary directory and check its bytes before cleanup.
- In both languages, press Refresh, switch grid/list, trash via the model and press Undo in
  the native Library. The context menu's Trash action remains a manual check.

## Qualification status

**Status:** Acceptance contracts with partial automated verification. Package regressions and
synthetic native E2E have executed; live hardware, permissions, accessibility, performance, and
qualification remain pending. Notarized releases exist (stable 0.11.0, pre-release
0.12.2-beta1); their physical keyboard, Spaces and permission checks were not run. BACKLOG.json
records per-build gate, E2E and installation evidence.

Every automated test must produce machine-readable results. Image fixtures must declare their generator/source, license, scale, color space, dimensions, and expected output. Use fixed seeds for generated noise/geometry. Use golden outputs only where their provenance and expected meaning are documented; never bless a broken output just to make CI green.

## Capture, permissions, and geometry

### PERM-01 — Just-in-time permission and denial

Given a clean test user without Screen Recording or Accessibility grants, launching the app and opening a local image does not ask for screen access. Requesting screen capture shows the appropriate explanation and OS flow. Denial leaves menus/settings/import/edit/export functional. Accessibility is not requested for an ordinary screenshot. Mock-provider tests are supplemented by a real signed-app run.

### PERM-02 — Revocation and cancellation cleanup

While selecting, capturing, recognizing text, and collecting scroll frames, inject each of cancellation, target closure, display removal, screen lock, and permission loss. The app removes overlays, ends streams, releases frame handlers, ignores late completions, and produces no new clipboard or file write. Test canceled-operation completions arriving both before and after a replacement request.

### CAP-01 — Modes and source correctness

On each supported OS, capture a region, each display, a chosen window, a delayed target, and a repeated region. Compare a synthetic fixture's numbered corners and boundaries against expected output. Window ambiguity produces a chooser. Cursor/shadow toggles change only the declared content. The app's checkerboard overlays and reference pins are absent by default.

Window background: with Solid color, a window capture exports with no transparent pixel: its
corners show the colour, its half-transparent shadow is composited over it once, the opaque body
is unchanged, and a secure mask over a corner shows its own fill. Exporting twice gives identical
bytes; Transparent keeps today's alpha; region, display, imported and pasted images stay
transparent (`WindowBackgroundCompositeTests`, `CaptureCoordinatorTests`). The Capture pane
control is checked in bilingual `settings`; a live window capture remains a physical check.

### CAP-02 — One active capture and no idle recording

Invoke region capture from a different application's Space using the global shortcut and
from the menu icon. Selection must stay on the current desktop/display, retain Escape,
Return and Space handling, and avoid activating an editor in another Space. Synthetic
checks require another foreground PID and continuous activation observation; physical
hotkeys, fullscreen and multiple displays need the manual desktop matrix.

Rapidly invoke capture 20 times. Assert the declared replacement/cancellation policy, maximum one active session, and no queued background captures. After completion/cancel, instrument zero active SCStreams and no new screenshot buffers while idle. A second process invocation reuses the existing application.

Include transitions between still and scrolling modes: a collecting/armed scrolling session cannot
start a still capture, and an active still capture cannot start scrolling. Existing visible windows
hide synchronously before selection and restore after success, denial, cancellation, or interruption;
already hidden windows stay hidden, child-window ownership survives, and closed windows stay closed.

Successful capture must present the real editor controller, not just create a document in an
offscreen host. Test a hidden app, inactive presentation, minimized editor reopening, normal
window level, active-Space/fullscreen-auxiliary policy, and canvas ownership after hosted-view
layout when activation succeeds (`editor-presentation`). Visibility cannot depend on activation
being immediate or guaranteed. Qualify actual fullscreen/Space/display transitions separately.

Synthetic focus qualification requires an owned normal-app foreground control that is active,
key and compositor-visible on the active Space. Missing readiness fails the scenario. An opaque
owned cover must fully occlude the editor before inactive presentation reveals it. Omission
controls for panel `makeKey()` and editor `orderFrontRegardless()` must fail; restore production
code before final gates. Cooperative activation is a separate positive control. App-local key
events do not qualify physical keyboard routing, IME or VoiceOver.

Every window Recortia constructs follows the active Space or joins all Spaces, and framework
windows are adopted before activation (`space-policy`); capture suspension leaves windows on
other Spaces untouched (`other-spaces`); screens are chosen by capture display, then pointer,
including negative origins (`screen-choice`). Physical qualification: with another app in a
fullscreen Space and a Recortia window left on a desktop Space, activating Recortia must not
change the active Space (`scripts/space-probe/run.sh stale <variant>`; 0 switches required).

### GEO-01 — Mixed-DPI desktop matrix

Use displays at 1x and 2x, a display to the left/above the primary, different resolutions, and a rotated display where hardware allows. Test all four selection directions, one-pixel edges, fractional logical coordinates, and display unplug/replug. Exported pixel bounds agree with the geometry contract; there are no inverted crops, seams, or silent cross-display resampling.

### GEO-02 — Property tests for transforms

For generated valid transforms, round trips agree within the documented subpixel tolerance before raster rounding. Crop and mask bounds always cover the intended source pixels after outward rounding and clipping. NaN, infinity, overflow, zero/negative sizes, singular transforms, and coordinates outside the image fail safely. Imported images have no invented screen-point scale.

## Editor, import, and pins

### IO-01 — Defensive import

Test valid PNG/JPEG; truncated headers; corrupt payloads; oversized declared dimensions; decompression bombs; unsupported animation; unexpected orientation; malicious metadata; a 64 MiB boundary; and a 40 MP boundary. Reject unsafe inputs without unbounded allocation, network access, source mutation, or app crash. Clipboard input occurs only after Paste.

Suspend an admitted read/decode and issue simultaneous Open/Paste/Drop and Add Image requests
across editor windows. Only one operation reads bytes; excess requests report busy without
clearing the active state. Cancel the admitted request: hold its slot until underlying work
returns, discard/release its result, and allow a subsequent import. Verify the shared app wiring
with the synthetic `import-admission` E2E scenario.

### EDIT-01 — Deterministic editor replay

Replay a fixed script creating each annotation, editing text, dragging/resizing/duplicating, changing z-order, cropping, and resizing the document. Undo every operation, redo it, and verify model equality and expected render. A complete pointer gesture is one undo group. Exercise the undo-budget boundary without breaking remaining commands.

For straight lines, exercise shortcut D through the native canvas, endpoint handles, Shift
constraint, canceled draft and one-step undo/redo. Literal exported pixels show stroke only,
without an arrowhead; an opaque redaction covers line pixels in the final artifact.

For curved arrows, retain exact legacy straight JSON/rendering and round-trip the optional
control. Exercise actual filled-head/shaft connection, alpha, extreme/short/collinear curves,
zero-width ink and malformed rejection. Native `curved-arrows` evidence must operate
Curved/Straight, distinguish mixed selection from the local future default, and commit Bend
X then Y through the real native field editor without losing X. Drag endpoints and the visible
midpoint, cancel, duplicate, resize, Undo/Redo and select painted ink rather than the empty
chord. Refuse invalid creation/bend/width/frame/movement before mutations; preserve Redo and
an unrelated continuous adjustment. Inspect actual curve pixels at displayed25%/200%,
minimum-width dark controls and marked-input refusal in both languages. Export paired-secret
PNG/JPEG with transformed source layers, magnifiers and masks, plus unmasked source/curve
positive controls. These tests do not qualify physical keyboard/VoiceOver/Spaces behavior.

For saved colors, press native Save/Apply/Remove controls in EN and PT-BR. Verify explicit
insertion order, duplicate/full disabled states, selected HEX labels, apply undo/redo, cross-editor
persistence and legacy sealed consent preservation. Future incompatible schemas and closed
editors refuse actions without writing bytes. Save/remove cannot alter annotations, export
settings, consent identity, clipboard or network sinks. The `saved-colors` scenario is required;
an unavailable accessibility tree is a blocked UI criterion, never a passing model substitute.

For text designs, operate Standard/Rounded/Monospaced native controls in both languages and
verify selected values, one-step undo/redo, new-text defaults, native reopen/confirm/cancel,
Unicode preservation, wrapping and 25%/200% zoom. Controls refuse during active native input
with an explanation. The `text-font-designs` and `text-layout-failure` scenarios are required.
The latter must paint a valid annotation before a finite-overflow text failure and prove that
the actual canvas clears those partial pixels and exposes a render notice. Export failures
must propagate rather than omit text. Minimum-width dark rendering and the RED family remain
required; these synthetic checks do not qualify physical IME/VoiceOver behavior.

The `text-decorations` scenario additionally operates Outlined/Boxed/Rounded Box/Monospaced
Box, verifies selected values and native fonts, white-fill/stroke input attributes, Unicode
insertion and marked-text preservation during zoom, literal live padding pixels and native
Reset with independent undo/redo. Background controls refuse during input. Exercise sole
and mixed selections: actual selected fill drives the color well, custom selected fills keep
Reset available even with a nil future default, and differing fills have an explicit mixed
description that returns through undo. Exercise all four decorated appearances with narrow
native wrapping and marked Unicode/RTL input at both zoom extremes. Check standard
and minimum-width dark layouts in both languages. High-zoom canvas/input drawing must not
change a pixel in the adjacent object-list surface. Actual exports prove all-seven-style
glyph/background bounds, transparent/custom/automatic fills, final group opacity and paired
secret source independence with transformed PNG/JPEG, topmost masks and magnifiers.

Start an image move immediately after a color/opacity adjustment. The adjustment's delayed completion
cannot split the move's undo group or revert the adjustment when the move is canceled. Editing only
an image's inspector Height preserves its aspect ratio and refreshes both size fields.

### EDIT-02 — Zoom, focus, and text composition

At 25%, 100%, 200%, and 800% zoom, the same document-space operation produces the same image geometry. Test keyboard nudging, panning, and hit targets. Accented Portuguese, emoji, right-to-left text, multiline editing, and an input method do not lose characters or accidentally trigger tool shortcuts. Text layout regressions use per-OS baselines where system typography differs.

Hold Space, transfer first-responder ownership to a sibling text view, release Space there,
then return and draw a rectangle: annotation creation and viewport offset stay correct.
Repeat for window key loss, app deactivation, and mid-pan interruption. An unrelated window's
notification must not interrupt the canvas; normal held/released Space remains a control.
The synthetic `canvas-focus` scenario covers these cases; live IME/VoiceOver checks remain separate.

Wheel zoom: off, a real wheel event scrolls and ⌘-wheel zooms; on, a mouse-wheel event (no
scroll or momentum phase) zooms with the point under the pointer fixed, ⌥-wheel scrolls, a phased
(trackpad) or momentum event still scrolls, and Reverse zoom direction inverts the same movement
(bilingual `editor-zoom`; model rule and math in `EditorZoomPreferenceTests`). Physical mouse,
Magic Mouse and trackpad checks remain manual.

### PIN-01 — Reference lifecycle

Create five pins, reach the budget limit, move between displays/Spaces, vary opacity, close the editor, and close each pin. No invisible window blocks user input. Closing pins releases their retained snapshots. A source-document privacy-epoch change updates or invalidates linked pins and prevents a stale raw view from being re-exported.

### PIN-02 — Pin copy, drag-out, and switching

Pin a capture, copy it, and drag it out: the clipboard and the promised file hold the same
sanitized, freshly encoded image as the editor's 1× export, with no other pasteboard types.
Redact the source, close the pin, or close all pins while a drag offer waits: the receiver gets
no file and the outcome is stale or canceled, never delivered. A pin added from a raw image is
refused. Each new pin is a normal-level window that AltTab lists; RED-01's paired-secret
comparison holds for the pin's clipboard and drag-out bytes.

### PIN-03 — Keep on Top and click-through

A new pin is normal-level and takes clicks. Keep on Top floats it and keeps it on every Space;
Click Through is unavailable until then, makes the pin ignore the mouse and shows a lock, and
ends when Keep on Top is turned off. Unlock All Pins, in the menu bar and the menu-bar extra, is
enabled only while a pin is click-through and restores clicks on every pin. A shown floating pin
keeps Recortia in ⌘Tab and the Dock. Synthetic: `PinLayeringTests`, E2E `pin-on-top`; clicks
reaching another app and third-party switcher listing stay physical.

## Redaction and export — release blocking

### RED-01 — Source-independence metamorphic test

Generate two same-sized source images identical outside a secret region but radically different inside it: text in one, random pixels in the other. Apply the same fully covering solid mask and the same edit recipe. Compare decoded exported pixel buffers; they must be identical, including transformed edges and every derived view that references that asset. Compare metadata against the same allowlist.

Repeat for PNG, JPEG after decoding, clipboard PNG, and drag-out files; later apply it to upload payloads. Repeat through crop, 0.5x/1x/2x resize, blur adjacency, rotated/scaled image layers, alpha handling, a magnifier, and duplicate references to the same asset. This tests dependence on hidden source pixels; failure to recognize text with OCR alone is not a sufficient test.

### RED-02 — No hidden original representations

Inspect PNG chunks, JPEG metadata, all advertised pasteboard types, file promises, exported bytes, thumbnails, and diagnostic attachments. Assert no original layers, OCR strings, source filename, location, custom document payload, original TIFF/file URL, or unredacted preview. Decode fully transparent pixels and check that forbidden source RGB data was not preserved. Essential sRGB interpretation remains valid.

### RED-03 — Mask edges and dependent caches

Mask text touching each image edge and pixels under fractional transforms; then zoom, resize, undo/redo, change the mask, and re-run OCR/magnifier/pin/export. Outdated revisions and privacy epochs cannot reintroduce data. Source-bound redaction propagates to all uses of the same asset. Unsupported transform mappings produce an error/explicit safe flatten path, never an insecure fallback.

### RED-04 — Honest redaction boundary

The UI distinguishes solid redaction from cosmetic obfuscation, and does not call blur/pixelation secure. Independently imported duplicate secrets and earlier exports are explicitly outside automatic propagation. A canceled redaction/export operation does not silently copy the original. User-visible help does not claim complete secret detection or forensic erasure.

### EXP-01 — Single export pipeline and visual fidelity

For each supported format and scale, render the same snapshot through every sink and verify equivalent decoded output under declared encoding differences. Preview/crop/annotation positions match export. PNG alpha and JPEG background are correct. Cosmetic effects cannot bypass masks. The clipboard advertises only the permitted sanitized representation.

### EXP-02 — Commit and failure semantics

Inject render failure, encoding failure, clipboard failure, denied folder access, destination collision, disk full, unplugged volume, and canceled drag. No false success notification. A prior destination file survives a failed atomic save. Clipboard is untouched on failure before write. Successful committed writes are not described as canceled/retracted. Drag receivers get a complete file for the transfer lifetime.

From quick actions, save a photographic JPEG and a transparent PNG through Save Optimized Copy.
Match the advertised format, dimensions and byte count to the actual file. Test a configured
preferred folder, exact-path replacement and a delayed picker during a new capture selection.
Declining replacement preserves the original file.

### EXP-03 — Automatic save folder

Through the real Settings › Export controls with a scripted folder panel: turning automatic save
on without a folder asks for one; Cancel, or a folder whose access cannot be remembered, changes
nothing. A chosen folder (including a long, non-ASCII name that stays truncated without moving
Choose…) receives one decodable image per still capture, never replacing files that share the
generated name, and nothing is written elsewhere. Choose… replaces the folder; Remove forgets it
and turns automatic save off together. A folder that disappears stays remembered, Settings says
it is unavailable, and the capture's save fails visibly. Older and sealed preferences load
without losing consent; automatic save is never on without a folder (bilingual
`automatic-save-settings`; unit guards in `AutomaticSaveSettingsTests`).

## OCR and pixel tools

### OCR-01 — Local recognition corpus

Build a versioned corpus with at least 100 synthetic screenshots balanced between English and Portuguese, varied system font sizes, light/dark themes, punctuation, digits, accents, multiline text, and code. Report character error rate on a separate clean typed-text subset and on the full corpus. Proposed clean-subset gate: CER <= 1%; do not represent that as universal OCR accuracy. Record actual Vision request revision and language configuration.

Verify bounding-box alignment, raw versus normalized output, supported-language discovery, cancellation, and privacy-epoch invalidation. A no-text result does not clear or replace the clipboard. Disconnected-network tests succeed after any OS-provided language resources required by the environment are already present; report any unavailable system resource rather than silently fetching through a custom service.

In the bilingual quick-actions scenario, use Copy Text on a synthetic accented fixture through
the real Vision adapter. Refuse blank or failed results, and keep the prior clipboard on a late
result after capture suspension. Confirm package coverage identifies full-size sanitized pixels
and keeps the action bounded when a canceled render or recognition still runs.

### OCR-02 — QR payload safety

Decode fixtures for ordinary text, HTTPS, unsupported schemes, payment/Wi-Fi-like payloads, and malformed codes. Compare expected payload bytes. Nothing opens, connects, executes, pays, or modifies system settings automatically. User cancellation leaves other app state unchanged.

### PIX-01 — Measurements and colors

Use an sRGB chart with known encoded RGB values and exact geometry. HEX/RGB output matches the defined pixel sampling method, ruler distances remain invariant under editor zoom, and point/pixel labels are unambiguous. A nearest-neighbor loupe does not interpolate. Imported images do not acquire a fictitious Retina scale.

Each copy format matches reference strings, including alpha 0 and rounding; OKLab matches Ottosson's
published example pairs; WCAG contrast matches published pairs (#777777 on white is 4.48:1, failing AA
for normal text). Darkest sampling over a synthetic glyph finds it, and point or darkest sampling over a
secure mask returns the mask fill, never the hidden pixel (`colour-tools`, both languages).

Oversized finite document coordinates yield no sample; extreme loupe radii clamp to the image without
integer overflow. Rapid output-preview toggles retain one in-flight render and discard canceled results.

## Scrolling and composition

### SCR-01 — Deterministic stitching fixtures

Feed synthetic overlapping viewport sequences of known pages with randomized bounded scroll increments, fixed headers/footers, animated regions, and subpixel-rendering noise. Verify reconstructed content order, exact line sequence, no missing/duplicated rows, and documented seam tolerance. Check stationary frames and end-of-page detection. Do not use broad SSIM as the only metric: it can conceal missing text.

### SCR-02 — Ambiguous and partial results

Provide low-texture pages, identical repeated rows, insufficient overlap, reverse scrolling, lazy-loading reflow, and frame gaps. The matcher either reconstructs correctly or pauses/rejects uncertain frames; it never labels an invalid stitch successful. Manually accepted partial outputs carry a reason and remain editable. Confidence calibration uses held-out fixtures, not only the implementation's development examples.

### SCR-03 — Real application compatibility

Test manual and automatic modes in the declared Safari, Chrome, and native-scroll-view targets on macOS 26/27. Record app versions, display configuration, scroll settings, and successful/limited/unsupported outcomes. Include Terminal/virtualized content and a scroll modifier as negative cases. Accessibility denial keeps manual mode available. Target/focus change immediately stops synthetic scrolling.

### SCR-04 — Limits and cancellation

Exercise the 120-second, 200-frame, 40-MP, 32,768-side, 20,000-default-height, and memory-budget limits independently. Accepted-frame buffers remain bounded. Stop remains responsive. Partial results do not cause an encoder allocation beyond the declared budget. No raw temporary image files are created merely to evade a memory limit.

### COMP-01 — Composite rendering and redaction

Combine at least three images with scaling, opacity, overlap, a background, rounded corners, shadows, spotlight, and magnifier. Verify order, aspect ratios, crop, and output size. Reject render-graph cycles. Re-run RED-01 through RED-03 after every new derived effect or export-capable surface.

Each aspect preset's output is an exact ratio no smaller than the padded content; a synthetic
window with an asymmetric translucent margin is centred by its opaque body with Balance on and by
its box with it off; a radial gradient has its centre colour in the middle and its edge colour at
the corners; all six PNG aspect presets match their size pixel for pixel; a document written before
presets decodes unchanged. A saved default framing reaches new captures only (`framing-presets`,
both languages, with dark companions).

Save a named recipe, change the current framing, then apply the recipe through the Image
inspector. The next export matches the pixels from before the change. Check one-step undo and
redo, 64-byte names, invalid and duplicate names, stale recipe identities and unchanged defaults
after rename or delete. Persist only admitted preferences.

Draw a translucent border and a rotated watermark on a synthetic output. Verify all four edges,
the chosen anchor, unchanged output dimensions and consistent preview and export at two scales.
Change pixels only under a secure mask and require unchanged decorated output. Confirm legacy
presentation data has no decorations and reject invalid text, opacity, rotation and widths.

## UX, privacy, performance, and release

### UX-01 — Keyboard, accessibility, and localization

First launch presents a skippable feature tour covering local processing, capture/import/scrolling,
editing/redaction, recognition/pixel tools, composition/pins, sharing and shortcuts in EN/PT-BR.
Continue walks every page without marking completion early; Back cannot leave the first page;
Skip on any page and final Done persist completion. The menu-bar Feature tour command reopens
the first page without resetting completion, shortcuts, automatic exports, upload consent or
permissions. Closing without Skip/Done leaves an unfinished first run unfinished. The actual
onboarding window follows SpacePolicy; all text is reachable by scrolling and controls by
keyboard. The tour performs no capture, export or permission request. Synthetic `onboarding`
evidence covers navigation and rendering; physical VoiceOver and TCC remain separate.

Verify essential flows using the keyboard; inspect VoiceOver labels and the annotation list; test Reduce Motion/Transparency, increased contrast, focus visibility, and dark/light appearance. Test EN/PT-BR including longer strings and error messages. No control is icon/color-only without an accessible name. The custom canvas exposes deliberate accessibility elements.

### PRIV-01 — Network, persistence, and diagnostics

On a fresh install with update checks off, exercise every v1 core feature while observing app-initiated network traffic. There must be none. Before any explicit save/drag, inspect app-controlled directories for screenshot/OCR persistence; settings-only writes are allowed. Logs contain no test secret strings, QR data, file/window titles, or image content. Explicit diagnostics have an inspectable preview.

### PERF-01 — Performance and lifecycle evidence

Run SPEC.md's stated performance scenarios with the specified sample counts and actual physical hardware. Attach timings/footprint summaries and Instruments traces without sensitive pixels. Separate cold/warm results and human delay. After 200 capture-close cycles, inspect retained object counts and steady-state footprint. If a target fails, record the failure instead of silently redefining the endpoint.

### PERF-02 — Window-open latency

`scripts/e2e.sh --only window-latency` times each window from construction to its first drawn
frame (ordered transparent): the editor for a decoded document, Settings on first open and when
reopened, onboarding, and a pin, five samples each, synthetic images only. Every median stays
under 50 ms on the build host, recorded in `report.json` and `work/window-latency.json`. The
build host is a seed OS and the runner is a Debug build, so this is a regression budget, not
PERF-01's stable-hardware qualification. A missed budget is recorded, never redefined.

### UX-02 — Window presence

Opening Recortia shows onboarding (first run) or Settings, so it is in ⌘Tab and the Dock; an
open-application event marked `keyAELaunchedAsLogInItem` shows no window once onboarding is
complete (unfinished onboarding still appears). With no window,
Recortia has no Dock icon. Physical checks include opening the installed app (Settings appears)
and a real login with Open at login enabled (no window; the `launch` log says `loginItem`). Opening an editor, Settings, onboarding, or a pin makes it a
regular app before it activates; minimizing keeps it regular; capture suspension and ⌘H keep it
regular; closing the last window returns it to accessory on the next turn, without an
intermediate demotion when one window replaces another. A Dock click restores a minimized
window. The visible app menu offers Settings (⌘,) and Quit (⌘Q through the unexported-edits
confirmation). Physical check: AltTab lists editor, Settings and pins, and ⌘Tab lists Recortia,
over a desktop and over another app's fullscreen Space without switching Spaces.

Keep running in the menu bar (Settings › General, on by default): on, closing the last editor
leaves the process in the menu bar as an accessory app. Off, closing the last window requests
termination exactly once, after an automatic save in progress has written its file or reported
its failure; another window, a same-turn replacement, a minimized window, a pin, a capture
started right after the close (and cancelled), a refresh without a close, the preference turned
back on, or a window opened while waiting all keep Recortia running. Cancelling an edited
editor's discard question keeps the editor and the process (bilingual `last-window`). Child
processes of the runner prove real exit through `NSApp.terminate` (pin, then last window) and a
process still running with the preference on or after a launch without a window.

Menu-bar icon (Settings › General, shown by default): the switch turns it off, and only the first
time says how to get back; turning it on or off again says nothing, and keep running stays on.
With the icon hidden, reopening Recortia shows Settings and closing it returns to accessory
without quitting (bilingual `settings` and `launch-presentation`; `MenuBarIconTests`). Physical
checks: the status item leaves and returns, and opening the installed app from Finder or
Spotlight with the icon hidden shows Settings.

### REL-01 — Independent build and CI boundary

A clean checkout builds with documented, locked inputs and no maintainer account required for unsigned checks. PR workflows contain no release credentials or privileged untrusted checkout. Verify dependency/license inventory and declared toolchain against the produced artifact. Untrusted fork jobs never run on the live-capture test Mac.

### REL-02 — Signed distribution and update safety

With explicit release approval, build from the reviewed tag, sign, notarize, staple, and verify the downloaded artifact on a clean test user. Verify TCC behavior across upgrade and an offline launch. Test valid, corrupted, wrongly signed, interrupted, and OS-incompatible updates; reject unsafe updates while retaining the working app. Document release identity and recovery procedures without exposing keys.

## Gate summary

- **0.1:** PERM, CAP, GEO, IO, EDIT, PIN, RED, EXP, OCR, UX, PRIV, relevant PERF and REL cases pass. No scrolling or pro-tool parity claim.
- **1.0:** All v1 cases pass, with a published scroll compatibility matrix and complete EN/PT-BR/accessibility review.
- **Extensions:** NET-01 covers owner-authorized GitHub upload (2026-10-01, ADR-006).
  AUTO/AI and other providers remain deferred. Existing privacy/export gates continue to apply.

### NET-01 — Optional GitHub upload

Suspend an upload before its write, revoke consent and enable the same destination again.
The old capture must never be sent. Repeat with destination away/back, preferences reset,
and revocation during rendering or an earlier automatic-copy step. Unrelated settings must
not invalidate valid consent. New captures can use the newly granted consent.

Fresh installs and migrated settings perform no requests. Saving a destination/token does not
enable upload; unsealed consent is dropped. Enabling requires separate confirmation naming
the destination and explaining pre-edit upload and Git history retention.

Exercise public/archived/malformed/moved repositories, invalid destination/header injection,
missing/inaccessible tokens, denial/conflict/rate-limit/server errors, 8 MiB image and 2 MiB
response limits, redirect refusal, cancellation before/after PUT, stale revision/privacy/consent,
and same-intent retry. No overwrite, raw-image fallback, retry after indeterminate completion,
or promise of remote deletion is allowed.

E2E: real capture→pipeline→synthetic remote sink, cancellation of copy→save→upload, busy notice,
opt-out and native settings EN/PT-BR. RED/EXP/PRIV remain binding. Live credentials/transfers
require owner testing and are separate from synthetic evidence.

All unexecuted or hardware-dependent cases remain explicitly `unrun`/`awaiting_manual_validation`. A passing unit-test suite does not convert them to passed.

### Measurements on the M5, Xcode 27.3 (27C47), Debug

The same SwiftPM native-engine harness on the original and changed code measured 403.924 ms
and 0.0186 ms median respectively for the read batch. This measures reuse only. Scanning,
building the first result and updating selected items still take work proportional to row count.

| 1440 × 900 bands | PNG level 3 | PNG level 6 | Calculated GitHub body before → after |
| --- | ---: | ---: | ---: |
| One color | 5,763 | 1,365 | 7,730 → 1,866 |
| Two colors | 6,750 | 2,277 | 9,046 → 3,082 |
| Eight colors | 7,496 | 2,929 | 10,042 → 3,954 |

These are synthetic low-color cases. Higher compression can cost CPU. Measure representative
captures separately before extrapolating to total traffic or interactive latency.

## Multi-monitor Capture & Core Hardening (0.27.0)

- **Multi-monitor region overlay (`RegionOverlay`, `ScreenChoice`, `RegionPrecision`):** Verify
  frame placement across displays with negative/offset coordinates (`OverlayWindow.constrainFrameRect`),
  inclusive shared edges, non-stealing hover focus while a drag/selection is active, sibling clamp
  notice + sibling right-click drag reset, Return refusal over undersized selections, IEEE-754 edge
  rounding (`nextUp`/`nextDown`) at `1440 pt` `4:3`, and panel/Quick Actions/scroll anchoring on the
  capture's display.
- **Scroll, Imaging, Snapping & Library contracts:** Verify `ScrollSessionModel` preserves `.limit`
  and `.ambiguous` partial reasons when pauses overlap append or resume ends automatically via
  `isAtEnd`, `AutoScroller.targetIsCurrent` fails closed on incomplete occluding metadata,
  `CanvasSnapping` omits off-canvas guide positions for both move and resize, `SensitiveText` +
  `RenderRaster` preserve pixel/redaction invariants with framing + blur, and `LibraryStore.trash`
  returns `TrashOutcome` without losing partial Undo records.
- **Verification scope:** All `RecortiaKit` unit/conformance/TLA+ gates, localization parity, Debug &
  unsigned Release builds, and targeted bilingual E2E (`other-spaces`, `screen-choice`,
  `capture-precision` in `en` and `pt-BR`) pass. Full 74-scenario foreground-focus fixture E2E
  remains `unrun` while macOS console is locked (`IOConsoleLocked = Yes`, `unoccluded: false`).

## Library saves off the main thread and capture speed (0.28.0)

- **Library archive (`LibraryModel.archive`):** a save and its listing run off the main actor. A
  capture trashed while a save is listing the folder never comes back. A save cancelled or revoked
  before its write starts writes nothing (`LibraryArchive.tla`, `libraryArchiveInterleavings`,
  `libraryArchiveStopped`).
- **One permission per Library copy:** an edit or a close in any editor of the capture, the
  Library turned off, moved or reset, a screen lock and sleep each stop a copy whose write has not
  started. A write that has started finishes (ADR-015, decision 5). Turning the Library on again
  does not bring a stopped copy back (`NoWithdrawnWrite`, `withdrawalRevokesLibraryCopy`,
  `library`).
- **Automatic redaction with the Library on:** nothing is saved while masks are pending or after
  masking fails. Once the masks land, the masked capture is saved (`masksKeepTheLibraryCopy`,
  `library`).
- **Captures shown as a thumbnail or pinned** are saved to the Library when it is on (`library`).
- **After a frozen capture,** a new panel is ready before the next capture. The panel that showed
  the frozen frame is never used again (`latency-prebuilt`, `capture-precision`).
- **Global shortcuts:** a registration that fails is tried again without another app activation, and
  six presses in a row each capture once. A key lost while a menu was open or a shortcut was being
  recorded is noticed, and keys another Recortia command uses are refused. Of two commands that
  already share keys, only the first runs (`ShortcutStatusModelTests`, `shortcuts`).
- **Package tests** run optimized and fail when any of the four bundles reports no test
  (`scripts/test-packages.sh`).
- **Results:** what ran on the release commit, and what did not, is listed in
  [PR #90](https://github.com/mneves75/recortia/pull/90).

## Races found by driving the real classes, and overlay redraw (0.29.0)

- **State machines:** ten `*ConformanceTests` drive the shipped classes through every move in every
  state they reach, and Everystate checks each run against `specs/tla/`. `verify-tla.py` checks all
  13 specs and requires each planted bug to break the property it names.
- **Scrolling capture:** a frame that arrives during a scroll step, a quick Pause and Resume, a slow
  match and a pause before the first view each keep the capture going (`ScrollSessionConformanceTests`,
  `ScrollSessionModelTests`).
- **Lock and sleep** stop text recognition in open editors and withdraw a scrolling capture that still
  waits for the permission check.
- **Frozen region:** a frame older than 60 seconds is refused, also when the time runs out while the
  displays are being listed (`expiredFrozenSelectionCannotCommit`, `expiredFreezeNeverShows`).
- **Region overlay:** 72 seeded pointer moves on a live and on a frozen display draw the same bytes as a
  complete redraw (`capture-precision`). Changing Reduce Transparency or Increase Contrast with the
  overlay open showed at the next pointer move until 0.29.1.
- **Published build:** hosted Macs with macOS 26 and 27 download it, check signature, notarization and
  checksum and that Recortia's team signed it, open it and quit it (`published-app.yml`).
- **Results:** what ran, and what did not, is in `progress.md` (2026-12-24) and the release notes.

## Defects found by reviewing 0.29.0 (0.29.1)

- **Library:** a copy that cannot be written is reported once, and copies are PNG while exports are JPEG
  (`library`). A write that fails hands back its reason (`libraryArchiveStopped`).
- **Scrolling capture:** no step is sent while a frame is being matched (`NoStepDuringMatch` in
  `ScrollSession.tla`, `ScrollSessionConformanceTests`).
- **Drag to another app:** an offer that ended cannot be claimed (`EndedOffersNothing` in `DragOffer.tla`),
  and closing the panel still reads as canceled (`ExportConformanceTests`).
- **Checked once, without a permanent test:** closing the real drag panel, a copy just before a lock, a
  selection of the capture before, an accessibility change with the overlay open, an answer given just
  before a lock, and a lock during a text-only redaction. Each check failed without its fix and passed with
  it. These functions are too small for a test of their own under the owner's rule.
- **Results:** what ran, and what did not, is in `progress.md` (2026-12-26) and the release notes.

## Defects found by reviewing the source of 0.29.1 (0.29.2)

- **Unfinished cover:** Copy, Save, Print, Drag, Pin and slices are refused while an area that hides pixels is
  being drawn (`unfinishedCoverRefusesExports`). A copy whose image was still being made when one began does
  not leave either, automatic or not (`coverDuringRenderStopsCopy`), nor does its Library copy
  (`withdrawalRevokesLibraryCopy`).
- **Memory:** a closed editor window, its controller and its model are released (`editor-release`).
- **Library:** Trash, PDF and Stitch leave a file alone when it is no longer the one the list showed
  (`libraryActionsSkipReplacedFiles`), also when it is replaced while an earlier page is drawn. Undo keeps a
  capture whose name is taken (`libraryUndoKeepsBlockedCapture`) and leaves another file in the Trash alone
  (`libraryUndoSkipsAnotherTrashedFile`). A capture that lost its screen access while it became a pin is not
  saved, also when the pin was closed first (`library`). An export whose permission ended writes nothing (`LibraryPDFExporterTests`,
  `LibraryStitchExporterTests`).
- **Automatic masking:** numbers with a typographic dash, and text that Vision splits or joins
  (`SensitiveTextTests`, `fragmentReadingsKeepNeighborsApart`).
- **State machines:** a drag that leaves a partial file is reported (`LeftoverIsReported` in `DragOffer.tla`),
  and a lock ends every pin still being drawn and keeps the others (`LockKeepsPins` in `PinSlotLifecycle.tla`).
- **Scrolling capture:** joins are marked where they are when the page has a fixed footer
  (`ScrollSessionModelEndingTests`, `ScrollHorizontalTests`).
- **Known limit:** a Library capture over 64 MiB is saved, but its thumbnail, PDF and Stitch refuse it.
- **Results:** what ran, and what did not, is in `progress.md` (2026-12-27) and the release notes.
