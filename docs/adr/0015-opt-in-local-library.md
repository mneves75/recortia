# ADR-015: Opt-in sanitized local capture library

**Status:** Owner-approved scope expansion (2026-12-02, relaxing the no-local-library default boundary in `AGENTS.md` strictly as an opt-in, sanitized-output-only capability).
**Requirements:** FR-06 (secure redaction), FR-07 (ShareSnapshot export boundary), FR-14 (Settings & privacy), Scrunny Parity Track 3.
**Verification:** `LibraryStoreTests`, `LibraryPrivacyTests` (RED-family), `SettingsIntegrityTests` (HMAC consent seal), `ArchitectureBoundaryScanTests`.

## Context

Recortia's default contract is volatile in-memory sessions with no background screenshot archive (`SPEC.md §2, §9`, `THREAT_MODEL.md`). However, users who capture dozens of screenshots per day want a fast, local, on-device library sorted by application with grid/list browsing, `⌘K` search, and safe Trash-based cleanup with Undo.

A naive library implementation (such as storing `original.png` alongside a removable overlay manifest and raw window titles in `.meta.json`) violates Recortia's two strongest guarantees:
1. **Redaction confidentiality (FR-06 / ADR-013 F1):** storing unredacted source pixels on disk alongside removable masks means redacted pixels remain recoverable from disk.
2. **Metadata minimization (FR-07 / §9):** recording arbitrary browser/app window titles or URLs in filenames or unencrypted sidecars leaks private session titles, document names, and tokens.
3. **Confused-deputy protection (`THREAT_MODEL.md`):** on a non-sandboxed macOS build, an unsealed preference toggle would allow a same-user process without Screen Recording permission to turn on background archiving to a folder it reads.

## Decision

1. **Strictly opt-in and HMAC-sealed.**
   - `Preferences.keepsLocalLibraryChoice: Bool?` defaults to `false` (and `nil` for legacy blobs so older builds decode unchanged).
   - `Preferences.libraryFolderBookmark: Data?` stores the user-chosen library folder (authorized explicitly via `FilePanelPresenter`).
   - Both `keepsLocalLibrary` and `libraryFolderBookmark != nil` are included in `Preferences.grantsSideEffects` and cleared by `withoutSideEffectConsent`. A tampered or unsealed preferences blob drops library archiving fail-closed.

2. **Sanitized `ShareSnapshot` bytes only — zero unredacted originals on disk.**
   - Every item stored in the Library is written **strictly from an immutable `ShareSnapshot`** produced by `ExportPipeline`.
   - Raw `ImageAsset` instances and unredacted source layers are **never** written to the library directory.
   - When automatic redaction (FR-06) is enabled, a capture is saved to the Library **only after** automatic redaction settles on the frozen masked session (identical to `ExportCoordinator.automaticExportPlan`). If masking fails, cancels, or times out, nothing is written to the Library.
   - Re-saving an edited/redacted capture to the Library writes a fresh sanitized `ShareSnapshot` atomically through `FileSink`.

3. **Content-free, bounded metadata & folder organization.**
   - Captures are stored as plain sanitized `.png` files inside user-visible folders (at most 1 level of app subfolder under the library root, e.g. `Safari/Recortia-2026-12-02-164500.png`, or root `Unfiled/`).
   - Folder attribution uses **only the sanitized source application display name** (when available and explicitly enabled), **never** window titles, URLs, or recognized text in filenames.
   - Optional lightweight sidecar index (`.recortia-library.json` inside the library root, owner-only `0600`) stores only item IDs, relative paths, creation timestamps, pixel dimensions, source app name, and optional user-entered display labels — bounded to 4 MiB and never storing raw unredacted OCR or private window titles.

4. **Atomic writes, safe reads, and Undoable macOS Trash.**
   - Every image write goes through `FileSink` (same `0700` staging and atomic publish guarantees).
   - Every read validates path containment (no `..`, no symlinks via `O_NOFOLLOW | O_NONBLOCK`, regular files only) and decodes images through `ImageDecoder` / `ImportLimits`.
   - Deleting one or more captures (or running "Clean up older than 7 / 30 days") uses `FileManager.default.trashItem(at:resultingItemURL:)`, recording the exact `(originalURL, trashedURL)` pair in a bounded in-memory undo stack so **Undo (`⌘Z`)** restores the exact files cleanly without ever calling permanent `removeItem`.

## Alternatives rejected

- **Store `original.png` + `.meta.json` editable project folders (Scrunny model):** Rejected — violates FR-06 and reproduces ADR-013's F1 defect where redacted pixels survive on disk behind removable masks.
- **Store window titles / guess browser sites from window titles:** Rejected — leaks private URLs, email subjects, and document titles into disk metadata and filenames.
- **SQLite database in `~/Library/Application Support`:** Rejected for v1 — plain folders of sanitized PNGs are directly inspectable in Finder, trivial to back up or delete, require zero migration machinery, and avoid opaque database corruption.

## Consequences

- `Preferences.grantsSideEffects` and `withoutSideEffectConsent` cover `keepsLocalLibrary` and `libraryFolderBookmark`.
- `LibraryWindowController` uses `AppPresence.present(_:)` and `SpacePolicy.follow(_:)` like every ordinary Recortia window.
- Physical Finder / Trash "Put Back" and cross-volume Trash behavior remain `awaiting_manual_validation` until exercised on hardware.

## Amendment (2026-12-02, 0.20.0): moves, Organize Now and the source-app index

- **Archive timing.** The decision to keep a capture is made when it completes, like the automatic
  export plan. With an editor, the library waits for `EditorModel.libraryArchiveBaseline()`: the
  session frozen when automatic masking settled. Failure, cancellation, the deadline, closing the
  editor, or a lock or sleep (the task sits in `AppModel.pendingAutomaticExports`) keeps nothing.
  Thumbnail and pin captures are kept too. The source app is the frontmost app's display name read
  when the capture completes, never Recortia itself.
- **Moves.** Move To, New Folder and Organize Now rename within the library root with
  `renamex_np(RENAME_EXCL)`: an existing file is never replaced, a taken name gets the next free
  ` (n)` suffix, and Undo skips a record whose old path is taken again. Folder names pass
  `LibraryFolderNameSanitizer` and must resolve to a real directory directly under the root.
- **Index.** `.recortia-library.json` (owner-only `0600`, at most 4 MiB and 10,000 entries) maps a
  root-level file name to a sanitized app name. It is written only with Organize by app on (the
  person's consent to keeping app names) for a capture that still had to be saved unfiled because
  its app folder could not be used; a capture saved unfiled with the option off clears any stale
  entry for its file name, so it never inherits another capture's app. It is
  untrusted input: read with `O_NOFOLLOW | O_NONBLOCK`, refused when oversized, and every entry
  must be a plain image file name and an already-sanitized app name. It is rewritten through a new
  `O_EXCL` file renamed into place, so a planted symlink is replaced rather than followed.
- **Copy.** Library Copy admits and decodes the file like File › Open, then copies a fresh
  `ShareSnapshot` through `ExportCoordinator`; file bytes never go to the pasteboard directly.
- **Isolation.** All disk steps run serially on `LibraryWorker` (an actor) off the main actor. The
  Trash is injectable (`LibraryStore.Trasher`), so tests and the E2E runner never use the person's
  Trash. Moves leave `LibraryStateMachine` counts unchanged, so `LibraryLifecycle.tla` still holds;
  the single Undo stack orders Trash and Move batches together. A batch that fails partway still
  pushes Undo for the files it already moved, and a result that arrives after the person chose
  another library folder is dropped rather than applied to the new one.
- **Verification.** `LibraryStoreTests` and `LibraryStoreReviewTests` (moves, collisions, hostile
  folders and index, partial batches, injected Trash), `LibraryModelReviewTests` (folder change
  mid-action), `EditorAutoRedactionTests` (`LibraryModel.archiveCapture` keeps a masked capture only
  after masking and fails closed) and the bilingual `library` E2E scenario.

