# Recortia × Scrunny Parity — First-Principles Engineering Spec (2026-12)

## 1. First-Principles Framing

### (1) What a top macOS/security engineer does here that wasn't asked
- **Refuses to copy architectural debt:** Scrunny's library writes unredacted `original.png` + raw window titles to `~/Pictures/Scrunny` and uses `NSPasteboard` with both PNG and TIFF representations plus `/usr/sbin/screencapture`. Porting those verbatim would destroy Recortia's `RED-01/RED-02` redaction proof and `THREAT_MODEL.md` confused-deputy boundary. Instead, we redesign the Library as **opt-in, HMAC-sealed, `ShareSnapshot`-only, and Trash-undoable**.
- **Preserves forward/backward preference compatibility (`PREF-01`):** Every new preference (`appAppearanceChoice`, `alwaysShowsInDockChoice`, `keepsLocalLibraryChoice`, `libraryFolderBookmark`, `Presentation.placement`, `Presentation.Background.image`) uses optional/backward-compatible Codable encoding so legacy blobs and seals decode cleanly.
- **Enforces pixel-exact arithmetic for social carousels:** Splitting a `W × H` sanitized image into `N ∈ {2, 3, 4}` slices must partition `0..<W` with zero 1px overlap, zero dropped right-edge pixels, and strict `RED-01` independence (every slice derives from the single sanitized `ShareSnapshot` raster).
- **Documents the `ADR-007` Dock tradeoff truthfully:** Always-regular activation policy (`alwaysShowsInDock`) can change how macOS presents overlays over fullscreen Spaces (`ADR-007`). We keep it opt-in (off by default) and keep `AppPresence` deterministic.

### (2) Rawest material started from
- `runelay/scrunny` raw Swift sources (`Sources/LibraryDisk.swift`, `Sources/Organizer.swift`, `Sources/Exporter.swift`, `Sources/Composition.swift`, `Sources/Backgrounds.swift`, `Sources/Appearance.swift`, `Sources/EditorCompose.swift`, `Sources/L10n.swift`).
- Recortia raw sources and records (`SPEC.md`, `AGENTS.md`, `THREAT_MODEL.md`, `docs/adr/0007-window-presence.md`, `docs/adr/0013-project-files.md`, `Packages/RecortiaKit/Sources/Domain/{Policies,Framing,Document}.swift`, `Packages/RecortiaKit/Sources/Imaging/RenderEngine.swift`, `Packages/RecortiaKit/Sources/MacPlatform/FileSink.swift`, `RecortiaApp/App/AppPresence.swift`).
- Primary Apple documentation (`FileManager.trashItem(at:resultingItemURL:)`, `NSApplication.appearance`, `NSAppearance.Name.aqua/.darkAqua`, `AppleLanguages`).
- Live verified toolchain: macOS 27.3 (`26C5056a`), Xcode 27.2 (`27B52`), Swift 6.4.2.

### (3) Specific methods & tools
- Pure-Domain value types & checked geometry (`FramingAspect`, `FramingPlacement`, `CarouselSplit`, `LibraryEntry`, `AppAppearance`) with zero AppKit imports (verified by `ArchitectureBoundaryScanTests`).
- Pixel-level `RED-01` information-dependence tests for bleed placement, custom image background, carousel slices, and library persistence.
- `FileSink` descriptor-bound staging for all library and carousel slice writes.
- Adversarial security review in a fresh context after implementation.
- Full repository verification: `swift test --package-path Packages/RecortiaKit`, `scripts/xcodegen.sh generate`, `scripts/check.sh --unsigned`.

### (4) Independent falsification criteria & 5-year hindsight
- **Falsifies correctness:**
  1. Any pixel inside a secure mask influencing any byte of a carousel slice, bleed-positioned export, custom-image-background export, or saved library PNG (`RED-01` failure).
  2. An unsealed or tampered preferences blob enabling `keepsLocalLibrary` or `libraryFolderBookmark` (`SettingsIntegrityTests` failure).
  3. Any carousel slice losing or duplicating columns (`sum(slice.width) != full.width`), or failing on odd widths (e.g. 1001 px ÷ 3).
  4. Symlink or `..` path traversal escaping the library root on scan, organize, or delete.
  5. Legacy preference JSON from v0.14–v0.18 failing to decode.
- **5-year hindsight:**
  - Keep the library storage format dead-simple (plain sanitized PNGs in human-readable folders + optional rebuildable index) so captures are still readable in 2031 even if Recortia no longer exists.
  - Keep custom image backgrounds referenced by in-memory `ImageAssetID` inside `Document` (never embedding megabytes of base64 in `Preferences` or `UserDefaults`).

---

## 2. Scoped Tracks

### Track 1 — App Shell Polish (`FR-01`, `FR-14`, `ADR-007`)
- `AppAppearance` (`system`, `light`, `dark`) stored in `Preferences.appAppearanceChoice: AppAppearance?`. Applied via `NSApp.appearance` live; exported/pinned pixels remain unaffected.
- `alwaysShowsInDock` (`Preferences.alwaysShowsInDockChoice: Bool?`, default `false`). `AppPresence` honors it while preserving `onLastWindowClosed` semantics.
- `AppLanguagePreference` (`automatic`, `english`, `portugueseBrazil`) in `Settings › General` managing `AppleLanguages` with an honest restart indicator (no fragile runtime bundle swizzling).

### Track 2 — Post & Framing Composition (`FR-13`)
- **`4:3` Aspect Preset** (`FramingAspect.landscape4x3`, ratio `(4, 3)`).
- **`FramingPlacement`** (`offsetX: Double`, `offsetY: Double`, `scale: Double` with finite bounds `offset ∈ -1.5...1.5`, `scale ∈ 0.25...3.0`, default centered `(0, 0, 1.0)`), plus one-click **Bleed Presets**: Centered, Bleed Right, Bleed Left, Bleed Top, Bleed Bottom.
  - Omitted from Codable output when `.centered` so legacy `Presentation` bytes stay identical.
- **Custom Image Background** (`Presentation.Background.image(assetID: ImageAssetID)`) decoded through Recortia's bounded `ImageDecoder` / `ImportLimits`, drawn with aspect-fill (cover) inside `RenderEngine.present`, never stored in `UserDefaults` (excluded from `validSavedFraming` so `UserDefaults` never holds image assets).
- **Carousel Split Export (`2`, `3`, or `4` slices):** `ExportPipeline.exportCarouselSlices(count:)` slices the single sanitized `ShareSnapshot` raster horizontally into exact contiguous strips covering `0..<width`, producing `N` immutable `ShareSnapshot`s saved atomically via `FileSink` into a user-chosen folder (`<base>-1.png` … `<base>-N.png`).

### Track 3 — Opt-In Sanitized Local Library (`ADR-015`)
- **Domain (`Domain/Library.swift`):** `LibraryItem`, `LibraryFolder`, `LibraryFilter`, `LibraryCleanupAge` (7 days / 30 days), `LibraryFolderNameSanitizer` (strictly ASCII/Unicode safe folder names, rejecting `.`, `..`, `/`, `:`, NUL, control chars).
- **MacPlatform (`MacPlatform/LibraryStore.swift`):**
  - Descriptor/containment-checked folder scanning (max depth 1: root + app subfolders, ignoring dotfiles and symlinks via `O_NOFOLLOW`).
  - Atomic sanitized PNG save via `FileSink.saveUnique(_:in:)`.
  - App-folder auto-organization (moves unfiled items into sanitized app subfolder with undo).
  - Trash-first deletion (`FileManager.default.trashItem(at:resultingItemURL:)`) + age-based cleanup (7 / 30 days) with reversible Undo stack (`moveItem` back to original location).
- **Features (`Features/LibraryModel.swift`):** `@MainActor @Observable` library state with search query (`⌘K`), folder selection, Grid/List mode, multi-selection, Trash + Undo, Organize Now, and Open in Editor (via `ImportCoordinator`).
- **UI (`RecortiaApp/Library/` + `SettingsView.swift` + Menu Bar):**
  - `Settings › General` (or dedicated Library section in Capture/Export): opt-in toggle + folder picker + status.
  - `LibraryWindowController` (`AppPresence.present(_:)`, `SpacePolicy.follow(_:)`, `⌘0` / Menu bar "Open Library…") + `LibraryView` (folder cards, Grid/List toggle, `⌘K` search field, Copy, Open in Editor, Clean up 7d/30d, Delete to Trash, Undo).
