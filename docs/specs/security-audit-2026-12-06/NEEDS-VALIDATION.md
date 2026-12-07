# Needs Validation Leads (2026-12-06)

## 1. `app.app-model.archive-to-library-untracked-task` (Phase 5 Verified)
- **Title:** Untracked library archive Task in `AppModel` writes captured screenshots to disk after screen lock, sleep, or editor close.
- **Affected boundary:** Device lock/sleep cancellation (`.screenLocked`, `.sleeping`) and editor session privacy/lifecycle gating vs persistent local library disk writes (`LibraryStore.save`).
- **Source trace:**
  1. `RecortiaApp/App/AppModel.swift:576` (`AppModel.handleCapture(_:)`): Routes capture to `.editor(let masks)` and invokes `runAutomaticExports` (line 591).
  2. `RecortiaApp/App/AppModel.swift:669` (`AppModel.runAutomaticExports`): Calls `archiveToLibraryIfEnabled` outside `pendingAutomaticExports`.
  3. `RecortiaApp/App/AppModel.swift:233` (`AppModel.archiveToLibraryIfEnabled`): Spawns an untracked `Task` awaiting `exporter.makeSanitizedSnapshot` (line 242).
  4. `RecortiaApp/App/AppModel.swift:245`: Post-await guard checks only `keepsLocalLibrary` and root equality, omitting `Task.isCancelled`, `!editor.isClosed`, `!editor.isMaskingPending`, and `editor.session.accepts(snapshot)`.
  5. `RecortiaApp/App/AppModel.swift:248`: Writes PNG to disk via `LibraryStore().save` -> `FileSink().saveUnique`.
- **Exact blockers:** `archiveToLibraryIfEnabled` is private inside the `RecortiaApp` target and no existing E2E scenario enables `keepsLocalLibrary` with `SystemEventMonitor` wired without editing the target; OS-enforced read-only/network-isolated execution of `xcodebuild` is unavailable on this host.
- **Resolution plan:**
  - **Local:** Add a synthetic E2E/unit test (wiring `SystemEventMonitor` for lock/sleep) enabling `keepsLocalLibrary` (`autoRedactsSensitiveText = false`), holding `makeSanitizedSnapshot`, triggering `.screenLocked`/`.sleeping`/`editor.close()`/`SecureMask`, and asserting zero files written.
  - **Deployment (owner-observed):** Enable opt-in Local Library with auto-redaction off, trigger a capture, immediately lock screen (`Ctrl-Cmd-Q`) or close the editor, and confirm no file is written.

## 2. Unresolved Phase 3 Candidate Pending Phase 5 (Strict 20-Agent Budget Cap)
- **`macplatform.library.unpinned-dirfd-and-stage-toctou`:** Passed Phase 3 independent validation (`confirmed`, `medium`, reproduced APFS inheritable read ACL on `.recortia-pdf-*.tmp` and overwritten `0600` file, plus closed `O_NOFOLLOW` dirfds in `LibraryStore.validatedDirectory` and `LibraryPDFExporter.isRealDirectory`), but strict 20-agent cap was reached before Phase 5 final record verification.
