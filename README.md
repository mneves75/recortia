# Recortia

A native, local-first macOS screenshot utility: capture, annotate, redact for real, read text,
and share from the menu bar. Nothing leaves your Mac unless you turn on the optional GitHub
upload. The local Library saves sanitized captures only when you enable it.

The **0.26.0 source candidate** (build 44) adds CSS HSL, HSB and AppKit to the color picker.
Switching copy formats keeps the Copy button in place. The Library reuses up to 48 thumbnails
in memory, and exports with small palettes use fewer bits per pixel without losing colors.
See the [measurements and limits](ACCEPTANCE_TESTS.md#performance-and-color-copying-0260).

Only visible Library selections participate in actions. Unchanged rows stay selected on refresh.
Switching the Library folder clears search, folder selection and Trash undo history. Restore
any captures you need before switching, or use Finder’s Trash afterward.

The latest published version is **0.24.2** (build 42;
[0.24.2 release](https://github.com/mneves75/recortia/releases/tag/v0.24.2)), built on the
distinguished overhaul from **0.24.0** (build 40), **0.23.0** (build 39), and **0.21.0** (build
37). **0.24.0**/**0.24.1** deliver vectorized opaque PNG encoding and `DecodePNGDirect`
decomposition, four new formal `everystate`/TLA+ state machines (`14` verified specs, `51` Swift
conformance traces), 28-vector security hardening (`SEC-45`–`SEC-47`), macOS 26 Library HIG polish
with bilingual `library` E2E coverage, CI workflow caching/sharding, and global `cccc` complexity
reduction. The latest UI polish (**0.23.0**) brings macOS 26 Liquid Glass floating panels and HUDs,
a full-bleed editor canvas with floating status pills and **Focus Mode** (`⌥⌘F`), unified-toolbar
Library cards inspired by `petekp/vignette` (MIT), and **0.22.0**'s WCAG-contrast keyline halos,
auto-straightening curved arrows, Draw-then-Type notes, multi-capture stitching, and `Report a
Problem…`. The physical checks listed under [Known limitations](#known-limitations) have not run.
What changed in each version is in [CHANGELOG.md](CHANGELOG.md). Qualification and local
installation records are in [BACKLOG.json](BACKLOG.json).

Recortia is an independent open-source project and is not affiliated with any other screenshot
app.

## Install

Recortia requires macOS 26 or later on Apple Silicon.

Download `Recortia-0.24.2.dmg` from the
[0.24.2 release](https://github.com/mneves75/recortia/releases/tag/v0.24.2), open it and drag
Recortia to Applications. To update, install a newer DMG the same way; there is no in-app updater
yet.

The Homebrew cask (`brew install --cask mneves75/tap/recortia`) still installs the older 0.12.4.

## What it does

- **Capture** a region, a display, or a chosen window, with a delay or by repeating the last
  region. Recortia's own windows are excluded, a region stays on one display, and existing
  Recortia windows are hidden while you select and restored afterwards.
- **macOS shortcuts.** ⇧⌘3 captures the display, ⇧⌘4 a region (press Space to pick a window),
  and ⇧⌘5 shows every capture mode at the pointer. They take effect once you turn off the macOS
  screenshot shortcuts in System Settings › Keyboard › Keyboard Shortcuts › Screenshots.
  Recortia never changes system settings itself and tells you which shortcuts macOS still holds
  ([ADR-005](docs/adr/0005-macos-default-shortcuts.md)).
- **Annotate** with text, straight or freehand-fitted curved arrows (with `< 8 pt` auto-straightening),
  lines, rectangles, ellipses, freehand, highlighter and numbered steps, optionally accented with a
  WCAG contrast keyline halo. Press `Return` on a selected shape, arrow or line (or **Add Note**) to
  type an attached label beside it. Select, move, resize, duplicate, reorder, crop, zoom and pan,
  with grouped undo.
  - Curved arrows have a bend handle and keyboard-editable coordinates.
  - Seven text appearances: standard, rounded, monospaced, outlined, boxed, rounded box and
    monospaced box, with a background color for boxed text.
  - A saved palette of up to 12 annotation colors is shared by all editors.
  - Tools and export actions sit in the window toolbar; blur, pixelate, erase, spotlight and magnifier
    are under Effects, and the pixel tools under Measure. The inspector's Format tab shows only
    the options for the selected objects or the active tool; its Image tab holds size, crop,
    framing, added images, and text and QR recognition. Toggle **View › Focus Mode** (`⌥⌘F`) to
    collapse or restore both columns around the full-bleed canvas.
- **Redact securely.** Solid redaction replaces source pixels before any resampling or effect,
  so the exported image does not depend on what was underneath. Blur, pixelate and
  background-matched erase are available and labeled cosmetic, never secure, on both inspector tabs.
- **Export deliberately.** Copy (one sanitized PNG), save (atomic, PNG, JPEG, HEIC or Automatic)
  or drag out through `FileSink`. Every export is freshly encoded with an allowlist of metadata
  (including fast streaming RGB24 and lossless palette PNG for opaque captures): no EXIF, GPS,
  thumbnails, text chunks or hidden layers. Automatic save, off by default, writes each still
  capture only to the folder you choose in Settings; removing the folder turns it off.
- **Read text and QR codes on device** with Vision, in English and Portuguese. QR payloads are
  shown as untrusted data; only http and https links open, and only when you click.
- **Pin** up to five images with adjustable opacity and 50/100/200% zoom, then copy or drag a pin
  out, reopen its sanitized pixels in the editor, or copy a validated automatic-upload link. Pins
  are ordinary windows, so window switchers list them, and Recortia appears in ⌘Tab and the Dock
  while any of its windows is open. It keeps running in the menu bar after the last window
  closes unless you turn that off in Settings › General.
- **Scrolling capture**, manual by default. Automatic scrolling is opt-in, scrolls downward and
  asks for Accessibility only when you turn it on. Ambiguous matches pause instead of producing a
  wrong stitch, and a session stops if its window, the foreground app or the display changes.
- **Pixel tools**: nearest-neighbor loupe, ruler with edge-to-edge span measurement, and an sRGB
  color picker with ten copy formats, which can average a 3×3 or 5×5 area.
- **Compose and present** several images on one canvas: side by side, background (solid, gradient,
  sanitized blurred-capture backdrop, or document-scoped custom image), padding, rounded corners, shadow, nine-position alignment, `4:3`
  and social aspect ratios, bleed placement presets, an inner mat, spotlight and magnifier callouts,
  and 2×–4× sanitized Carousel Split export. Auto-Trim removes uniform outer margins in one undoable crop.
- **Optional sanitized Local Library (`⌘0`):** off by default and HMAC-sealed (`ADR-015`). Saves only
  flattened, sanitized PNGs to your chosen folder (never unredacted originals or window titles),
  supports metadata-free multi-page PDF export (`LibraryPDFExporter`) and numbered multi-capture
  image stitching (`LibraryStitchExporter`), validates every thumbnail via `ImageDecoder`, and
  deletes strictly to macOS Trash with Undo restore.
  organized by app name, with Grid/List browsing, `⌘K` search, and Trash-first cleanup (7/30 days)
  with Undo.
- **Works on every desktop**: windows open on the Space you are using, including another app's
  fullscreen Space, and on the display you captured.
- A skippable first-run tour, one line per feature, which you can replay from **Feature Tour** in
  the menu-bar menu. Settings has seven panes: General (with Pins), Shortcuts, Capture (with
  Scrolling Capture), Export, GitHub, Privacy and Text Recognition.
  Every editor window opens at one size: the last size you chose, or a default that fits the
  screen.
- Follows the system's light or dark appearance. The editor's transparency checkerboard follows
  it on screen; exported and pinned images are unchanged.
- English and Brazilian Portuguese; keyboard accessible, with VoiceOver labels.

## Privacy

- Capture, editing and recognition run on your Mac. Recortia makes network requests only after
  you set up and enable the optional GitHub upload, which is off by default.
- Nothing is written to disk or the clipboard until you copy, save or drag out. Automatic copy
  and save exist, are off by default and apply to still captures.
- Screen Recording is requested at your first capture, not at launch; opening and editing images
  never needs it. Accessibility is requested only for automatic scrolling.
- The app is distributed outside the App Store without App Sandbox, because the sandbox forbids
  the Accessibility APIs that automatic scrolling needs
  ([ADR-002](docs/adr/0002-permission-and-sandbox-profile.md)).

Optional automatic masking (Settings › Privacy, off by default) covers e-mail addresses and phone
numbers that on-device text recognition finds in a new capture, a scrolling capture or an opened or
pasted image before the editor shows it or any automatic export sends it. It can miss text, so check
the image before sharing it.

Redaction protects the image you export. It cannot recall copies you exported earlier, including
automatic exports made before you redacted, or other apps' clipboard histories. Turn off
automatic copy, save and upload before capturing something sensitive.

## Optional GitHub upload

In Settings › GitHub, enter the owner/name of an existing **private** repository and a
fine-grained token restricted to it with **Contents: read and write**. Save the destination and
token, then enable and confirm automatic upload separately. The token stays in this app's
device-only Keychain, never in preferences or logs. Recortia creates no repository or token.

Still captures upload as sanitized PNG or JPEG under `screenshots/`, one commit per capture,
immediately and **before any later edit or redaction**. Images are limited to 8 MiB. Imports,
OCR-only captures and scrolling results are not uploaded. A successful upload shows a link in the
editor; private links need GitHub access.

Cancelling stops the batch's later actions. Once an upload has started, a timeout or cancellation can still leave it completed; Recortia
reports the uncertainty and does not retry by itself. Turning upload off or removing the token
does not delete remote copies or Git history. Keep the repository private
([ADR-006](docs/adr/0006-github-upload.md)).

## Build from source

You need stable Xcode 27.2 (27B52, `stable_xcode_baseline` in `TOOLCHAIN.json`) and
[XcodeGen](https://github.com/yonaskolb/XcodeGen). Select the Xcode installation for each command
with `DEVELOPER_DIR`; an app named `Xcode.app` may still be a prerelease build, and
by default `scripts/doctor.sh` rejects any build other than the stable baseline.

```sh
./init.sh check --unsigned    # resolves the toolchain, then: doctor, format lint, project freshness, tests, builds
./init.sh e2e --lang all      # scenarios through the real app in English and Portuguese
swift test --package-path Packages/RecortiaKit --filter <TestName>   # one test or suite
```

`./init.sh` picks the reviewed stable toolchain when it is installed and otherwise falls back to the
recorded release candidate, saying so. `scripts/check.sh` without `--unsigned` also builds the signed
app and needs the maintainer's signing identity. `scripts/e2e.sh` writes screenshots, `report.json`
and `provenance.json` under `.scratch/e2e/`; it needs an unlocked, idle desktop session, and it never
touches the real screen, general pasteboard, user defaults or Keychain. Releases are built by the
maintainer with `scripts/release.sh` from a `v<version>[-betaN]` tag.

`project.yml` owns the version and build number. After adding or moving source files, or
editing `project.yml`, run `scripts/xcodegen.sh generate` and commit the regenerated project.

The code is split into `RecortiaApp/` (AppKit and SwiftUI app) and `Packages/RecortiaKit`:
`Domain` (document model, geometry, state machines), `Imaging` (decode, privacy renderer,
export, OCR, QR, stitching), `MacPlatform` (ScreenCaptureKit, permissions, sinks), `Features`
(feature models) and `RecortiaFixtures` (synthetic test inputs). Module boundaries are described
in [docs/architecture/module-contracts.md](docs/architecture/module-contracts.md).

## Known limitations

- Not yet validated on hardware: live capture on 1× and mixed-DPI multi-display setups, macOS 26
  hosts, the scrolling compatibility matrix, VoiceOver and input-method passes, and the
  performance budgets. On the build Mac, the first opening of the editor and of Settings took
  longer than the 50 ms target (PERF-02).
- Physical keyboard, Spaces and permission checks were not run on 0.16.0.
- The editor's window toolbar has been checked only on macOS 27; on macOS 26 it may draw
  differently.
- VoiceOver and Full Keyboard Access have not been checked on the editor toolbar, its menu buttons,
  or the inspector's style tiles and color swatches.
- Automatic scrolling scrolls downward only.
- There is no in-app updater; update with a new DMG.

Automated coverage, per-build gate results and installation evidence are recorded in
[BACKLOG.json](BACKLOG.json) and the records under [docs/specs/](docs/specs/). Accepted
security residuals are in [THREAT_MODEL.md](THREAT_MODEL.md).

## Documents

[SPEC.md](SPEC.md) (product contract) · [AGENTS.md](AGENTS.md) (engineering rules) ·
[IMPLEMENTATION_PLAN.md](IMPLEMENTATION_PLAN.md) and [BACKLOG.json](BACKLOG.json) (tasks) ·
[ACCEPTANCE_TESTS.md](ACCEPTANCE_TESTS.md) · [THREAT_MODEL.md](THREAT_MODEL.md) ·
[docs/adr/](docs/adr/) (decisions) · [CHANGELOG.md](CHANGELOG.md) ·
[CONTRIBUTING.md](CONTRIBUTING.md) · [SECURITY.md](SECURITY.md). The original planning handoff
is kept in [docs/handoff/](docs/handoff/).

## License

[MIT](LICENSE). The app bundle includes this license and the notices of the pinned
KeyboardShortcuts and Sparkle packages; [THIRD_PARTY.txt](THIRD_PARTY.txt) lists every
third-party component and its license.

## Acknowledgements

The e-mail and phone-number patterns, tiled sweep and fragment joining behind automatic masking
are adapted from [Fosco](https://github.com/gabrielbuzziv/fosco) by Gabriel Buzzi, MIT, at commit
`cf6ca8d4f176a5c6628a6ccfdb2c2db0abaa5ba8`. Its notice ships in the app bundle
(`Fosco-LICENSE.txt`) and heads `Packages/RecortiaKit/Sources/Imaging/SensitiveText.swift`.
