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

5. **One permission per copy (Amended 2026-12-22, 0.28.0).**
   - The write runs off the main actor, so checking a setting or a document just before it can be too late. Each copy holds one `ExportLease` from its capture (`ExportCoordinator.beginLibraryCopy`) until the write claims it. Nothing else permits the write, and nothing renews it.
   - These withdraw it in the same main-actor turn: an edit, an area that hides pixels as soon as it is more than a click (0.29.2), or a close in any editor of that capture, including one opened from its thumbnail or pin; the Library turned off, moved or reset; a screen lock; and sleep.
   - Screen access withdrawn while an automatic pin is still being made ends the capture, and its copy with it (PERM-02). A pin already on screen is a finished capture, like a thumbnail: its copy is still saved (amended 2026-12-27).
   - The masks of automatic redaction are part of the copy, which waits for them, so they do not withdraw it.
   - Closing the thumbnail does not withdraw it either. The capture's pixels stay in memory until the copy ends (`ExportCoordinator.afterLibraryCopy`, amended 2026-12-24).
   - Replacing the folder in Finder does not withdraw it. macOS resolves the bookmark by path first, so a folder put in the Library's place becomes the Library for this copy and the next ones, as in 0.27.0.
   - A copy that fails for any other reason is reported, because often nothing else keeps the capture (`NoSilentLoss`, amended 2026-12-26). A withdrawn copy stays silent.
   - Copies are PNG whatever format exports use (`ExportCoordinator.makeSanitizedSnapshot`, amended 2026-12-26).
   - `LibraryArchive.tla` checks that no withdrawn copy is written (`NoWithdrawnWrite`).

6. **The file shown is the file acted on (Amended 2026-12-27, 0.29.2).**
   - Trash, PDF and Stitch act on a row only while its path still holds the file the listing showed: the same device, inode, size and modification time (`LibraryStore.ScanIdentities`). PDF and Stitch check it on each file they open. Otherwise nothing happens to that file and the Library says so.
   - Undo puts back what it can. A capture whose name is taken meanwhile stays in the Trash and stays in Undo. Another file that has the capture's name in the Trash by then is left alone.
   - PDF and Stitch hold one `ExportLease` per export. A screen lock and sleep withdraw it until the file is written.
   - A capture is filed under the app that owns the captured window. When no window was captured, it is filed under the app whose menu bar shows, read before the editor opens.

## Alternatives rejected

- **Store `original.png` + `.meta.json` editable project folders (Scrunny model):** Rejected — violates FR-06 and reproduces ADR-013's F1 defect where redacted pixels survive on disk behind removable masks.
- **Store window titles / guess browser sites from window titles:** Rejected — leaks private URLs, email subjects, and document titles into disk metadata and filenames.
- **SQLite database in `~/Library/Application Support`:** Rejected for v1 — plain folders of sanitized PNGs are directly inspectable in Finder, trivial to back up or delete, require zero migration machinery, and avoid opaque database corruption.

## Consequences

- `Preferences.grantsSideEffects` and `withoutSideEffectConsent` cover `keepsLocalLibrary` and `libraryFolderBookmark`.
- `LibraryWindowController` uses `AppPresence.present(_:)` and `SpacePolicy.follow(_:)` like every ordinary Recortia window.
- Physical Finder / Trash "Put Back" and cross-volume Trash behavior remain `awaiting_manual_validation` until exercised on hardware.
