#if DEBUG
    import AppKit
    import Domain
    import Features
    import Foundation
    import Imaging
    import MacPlatform

    @MainActor
    final class SyntheticExportGate: ExportService {
        private let exporter: any ExportService
        var holdNextSnapshot = false
        /// Holds every snapshot until `release`, also the ones that start meanwhile.
        var holdsAllSnapshots = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var isWaiting: Bool { !waiters.isEmpty }
        var waitingCount: Int { waiters.count }
        private(set) var snapshotCount = 0

        init(exporter: any ExportService) { self.exporter = exporter }

        func makeSnapshot(of session: DocumentSession, options: ExportOptions, date: Date)
            async throws(ExportServiceError) -> ShareSnapshot
        {
            snapshotCount += 1
            if holdNextSnapshot || holdsAllSnapshots {
                holdNextSnapshot = false
                await withCheckedContinuation { waiters.append($0) }
            }
            return try await exporter.makeSnapshot(of: session, options: options, date: date)
        }

        func makeSnapshot(
            ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
        ) async throws(ExportServiceError) -> ShareSnapshot {
            snapshotCount += 1
            return try await exporter.makeSnapshot(
                ofPinned: image, exportID: exportID, privacyEpoch: privacyEpoch, options: options, date: date)
        }

        func release() {
            holdsAllSnapshots = false
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    /// Records only synthetic sanitized snapshots. Never uses network or Keychain.
    @MainActor
    final class SyntheticGitHubUpload: GitHubUploadService, GitHubCredentialService {
        var snapshots: [ShareSnapshot] = []
        var hasCredential = false
        var holdBeforeCommit = false
        var holdAfterCommit = false
        private var waiter: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { waiter != nil }

        func release() { waiter?.resume(); waiter = nil }

        func store(_ token: GitHubToken, for destination: GitHubDestination) throws(GitHubUploadFailure) {
            guard token == (try GitHubTokenStore.validatedToken("ghp_synthetic")), destination.isValid else {
                throw .missingCredential
            }
            hasCredential = true
        }

        func remove(for destination: GitHubDestination) throws(GitHubUploadFailure) { hasCredential = false }

        func upload(
            _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
            isLive: @escaping @MainActor @Sendable () -> Bool,
            isCurrent: @escaping @MainActor @Sendable () -> Bool
        ) async throws(GitHubUploadFailure) -> URL {
            guard hasCredential else { throw .missingCredential }
            if holdBeforeCommit {
                holdBeforeCommit = false
                await withCheckedContinuation { waiter = $0 }
            }
            guard isCurrent() else { throw .staleDocument }
            snapshots.append(snapshot)
            if holdAfterCommit {
                holdAfterCommit = false
                await withCheckedContinuation { waiter = $0 }
            }
            guard
                let url = URL(string: "https://github.com/fixture/private-captures/blob/main/screenshots/\(intent).png")
            else {
                throw .invalidResponse
            }
            return url
        }
    }

    @MainActor
    enum AutomaticExportScenarios {
        static func regression(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let folder = harness.output.workDirectory.appending(path: "automatic-saves", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bookmark = try folder.bookmarkData()
            harness.settings.update {
                $0.preferredSaveFolderBookmark = bookmark; $0.autoCopy = true; $0.autoSave = true
            }
            let count = harness.clipboard.writeCount
            harness.exportGate.holdNextSnapshot = true
            let controller = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            let waiting = await E2EWait.until { harness.exportGate.isWaiting }
            try context.require("automatic copy waits at the real pipeline boundary", waiting)
            controller.model.cancelExport()
            harness.exportGate.release()
            let finished = await E2EWait.until { !harness.features.export.isBusy }
            context.check("cancel completes the automatic batch", finished)
            context.check("cancel leaves clipboard untouched", harness.clipboard.writeCount == count)
            context.check(
                "cancel prevents automatic save",
                try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

            harness.settings.update { $0.autoSave = false }
            harness.exportGate.holdNextSnapshot = true
            let running = Task { await controller.model.export(.copy) }
            try context.require("manual export is busy", await E2EWait.until { harness.exportGate.isWaiting })
            let messagesBefore = harness.messages.values.count
            let clipboardBefore = harness.clipboard.writeCount
            let busyEditor = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            // T1 review R-2: the new capture's automatic batch waits for the shared slot instead of
            // failing busy, so its editor shows no failure and nothing is written yet.
            try? await Task.sleep(for: .milliseconds(300))
            context.check(
                "busy automatic export waits without a failure in the new capture's editor",
                busyEditor.model.notice == nil && harness.clipboard.writeCount == clipboardBefore,
                "\(String(describing: busyEditor.model.notice)), \(harness.clipboard.writeCount - clipboardBefore) writes"
            )
            context.check(
                "a waiting automatic export with an editor open raises no modal alert",
                harness.messages.values.count == messagesBefore, "\(harness.messages.values)")
            // R3-D04a: Copy (⌘C) in another editor while the shared slot is taken submits nothing,
            // so no busy rejection replaces the editor's notice and the clipboard stays untouched.
            busyEditor.copyImage()
            try? await Task.sleep(for: .milliseconds(300))
            context.check(
                "Copy while another editor exports submits nothing",
                busyEditor.model.notice == nil && harness.clipboard.writeCount == clipboardBefore,
                "\(String(describing: busyEditor.model.notice))")
            harness.exportGate.release()
            _ = await running.value
            // Automatic copy stays on until the waiting batch has run: each step rechecks it.
            context.check(
                "once the other export finishes, the waiting automatic copy runs",
                await E2EWait.until {
                    harness.clipboard.writeCount == clipboardBefore + 2 && !harness.features.export.isBusy
                },
                "\(harness.clipboard.writeCount - clipboardBefore) writes")
            context.check(
                "the waited automatic copy reports no failure", busyEditor.model.notice == nil,
                "\(String(describing: busyEditor.model.notice))")
            harness.settings.update { $0.autoCopy = false }

            let destination = GitHubDestination(owner: "fixture", repository: "private-captures")
            try harness.github.store(GitHubTokenStore.validatedToken("ghp_synthetic"), for: destination)
            harness.settings.update {
                $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true)
            }
            let uploads = harness.github.snapshots.count
            let uploaded = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            try context.require(
                "capture reaches the GitHub sink", await E2EWait.until { harness.github.snapshots.count == uploads + 1 }
            )
            let snapshot = try context.unwrap("sanitized upload snapshot exists", harness.github.snapshots.last)
            let decoded = try E2EActions.decode(snapshot.bytes, "upload PNG", context)
            context.check("upload contains freshly encoded PNG", decoded.width > 0 && snapshot.format == .png)
            context.check(
                "upload carries the capture document identity", snapshot.documentID == uploaded.model.document.id)
            await E2EActions.snapshotEditor(uploaded, context, shot: "github-upload")

            harness.github.holdAfterCommit = true
            let canceled = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            try context.require(
                "upload has committed before cancellation", await E2EWait.until { harness.github.isWaiting })
            canceled.model.cancelExport()
            harness.github.release()
            try context.require(
                "confirmed upload remains visible after cancellation",
                await E2EWait.until {
                    if case .exported(.alreadyCompleted(.uploaded)) = canceled.model.notice { return true }
                    return false
                })
            await E2EActions.snapshotEditor(canceled, context, shot: "github-completed-after-cancel")

            for change in ["opt-out", "destination", "reset", "unrelated"] {
                harness.github.holdBeforeCommit = true
                let before = harness.github.snapshots.count
                _ = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
                try context.require(
                    "\(change): upload waits before the write", await E2EWait.until { harness.github.isWaiting })
                switch change {
                case "opt-out": harness.settings.update { $0.githubUpload?.automatic = false }
                case "destination":
                    harness.settings.update {
                        $0.githubUpload?.destination = GitHubDestination(owner: "fixture", repository: "other-private")
                    }
                case "reset": harness.settings.resetToDefaults()
                default: harness.settings.update { $0.jpegQuality = 0.75 }
                }
                harness.settings.update {
                    $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true)
                }
                harness.github.release()
                try context.require(
                    "\(change): pending upload finishes", await E2EWait.until { !harness.features.export.isBusy })
                context.check(
                    "\(change): re-enabled consent cannot revive an old upload; unrelated settings are allowed",
                    harness.github.snapshots.count == before + (change == "unrelated" ? 1 : 0))
            }
            for copying in [false, true] {
                harness.settings.update { $0.autoCopy = copying }
                harness.exportGate.holdNextSnapshot = true
                let before = harness.github.snapshots.count
                _ = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
                try context.require(
                    "copy=\(copying): rendering waits before upload",
                    await E2EWait.until { harness.exportGate.isWaiting })
                harness.settings.update { $0.githubUpload?.automatic = false }
                harness.settings.update { $0.githubUpload?.automatic = true }
                harness.exportGate.release()
                try context.require(
                    "copy=\(copying): automatic batch finishes",
                    await E2EWait.until { !harness.features.export.isBusy })
                context.check(
                    "copy=\(copying): revocation during an earlier batch step prevents upload",
                    harness.github.snapshots.count == before)
            }
            harness.settings.update { $0.autoCopy = false }
            harness.settings.update { $0.githubUpload?.automatic = false }
            _ = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            context.check("upload opt-out prevents additional sends", harness.github.snapshots.count == uploads + 3)

            // The batch is decided when the capture completes: a main-actor job queued right after
            // `handleCapture` returns (here, turning automatic save on) must not join this capture.
            // The folder is authorized again: the reset above cleared it, which would hide a save.
            // The scenario ends with the folder state it found, so later scenarios start as before.
            let foundBookmark = harness.settings.preferences.preferredSaveFolderBookmark
            defer { harness.settings.update { $0.preferredSaveFolderBookmark = foundBookmark } }
            harness.settings.update {
                $0.preferredSaveFolderBookmark = bookmark; $0.autoCopy = true; $0.autoSave = false
            }
            let wired = harness.features.capture.onCaptured
            harness.features.capture.onCaptured = { [weak app = harness.app, settings = harness.settings] completion in
                app?.handleCapture(completion)
                settings.update { $0.autoSave = true }
            }
            defer { harness.features.capture.onCaptured = wired }
            let copies = harness.clipboard.writeCount
            let renders = harness.exportGate.snapshotCount
            let savedBefore = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            _ = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            try context.require(
                "frozen batch: the automatic copy chosen at capture runs",
                await E2EWait.until { harness.clipboard.writeCount == copies + 1 && !harness.features.export.isBusy })
            let savedAfter = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            context.check(
                "frozen batch: automatic save turned on right after the capture does not save it",
                savedAfter == savedBefore, "\(savedAfter)")
            context.check(
                "frozen batch: only the copy rendered", harness.exportGate.snapshotCount == renders + 1,
                "\(harness.exportGate.snapshotCount - renders) renders")
            harness.settings.update {
                $0.autoCopy = false; $0.autoSave = false
            }
        }

        /// A batch's failures are never hidden behind another notice in the editor's single slot.
        static func feedbackRouting(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let url = try context.unwrap(
                "fixture URL", URL(string: "https://github.com/fixture/private/blob/main/a.png"))
            let uploaded = ExportOutcome.uploaded(url)
            func shown(
                _ route: (editorNotices: [ExportOutcome], messages: [ExportFailure], uploadAlerts: [URL])
            ) -> [String] {
                // The editor keeps only its last notice; every message is shown.
                (route.editorNotices.last.map { ["\($0)"] } ?? []) + route.messages.map { "message \($0)" }
            }
            let single = AppModel.routeAutomaticExport([.failed(.diskFull)], editorOpen: true)
            context.check(
                "a lone failure becomes the editor notice",
                single.editorNotices == [.failed(.diskFull)] && single.messages.isEmpty,
                "\(single)")
            let mixed = AppModel.routeAutomaticExport([.copied, .failed(.diskFull), uploaded], editorOpen: true)
            context.check(
                "a failure beside an upload is still shown", shown(mixed).contains { $0.contains("diskFull") },
                "\(shown(mixed))")
            context.check(
                "the upload link is still shown", shown(mixed).contains { $0.contains("uploaded") }, "\(shown(mixed))")
            let double = AppModel.routeAutomaticExport(
                [.failed(.diskFull), .failed(.clipboardFailed)], editorOpen: true)
            context.check(
                "two failures are both shown",
                shown(double).contains { $0.contains("diskFull") }
                    && shown(double).contains { $0.contains("clipboardFailed") },
                "\(shown(double))")
            let closed = AppModel.routeAutomaticExport([.failed(.diskFull)], editorOpen: false)
            context.check("without an editor a failure is an alert", closed.messages == [.diskFull], "\(closed)")
            let canceled = AppModel.routeAutomaticExport([.canceled], editorOpen: true)
            context.check(
                "canceled automatic exports stay silent",
                canceled.editorNotices.isEmpty && canceled.messages.isEmpty, "\(canceled)")
            let uncertain = AppModel.routeAutomaticExport([.failed(.upload(.completionUnknown))], editorOpen: true)
            context.check(
                "post-commit uncertain upload failure is still reported",
                uncertain.editorNotices == [.failed(.upload(.completionUnknown))], "\(uncertain)")
            let alreadyUploaded = AppModel.routeAutomaticExport([.alreadyCompleted(uploaded)], editorOpen: true)
            context.check(
                "already-completed upload link is still routed",
                alreadyUploaded.editorNotices == [.alreadyCompleted(uploaded)] && alreadyUploaded.uploadAlerts.isEmpty,
                "\(alreadyUploaded)")
            let unheldLink = AppModel.routeAutomaticExport(
                [.alreadyCompleted(uploaded)], editorOpen: false, thumbnailHoldsLink: false)
            context.check(
                "confirmed upload link without editor or thumbnail surfaces as an alert once (ADR-006)",
                unheldLink.uploadAlerts == [url] && unheldLink.messages.isEmpty, "\(unheldLink)")
            let heldByThumbnail = AppModel.routeAutomaticExport(
                [uploaded], editorOpen: false, thumbnailHoldsLink: true)
            context.check(
                "upload link held by the quick-action thumbnail raises no duplicate alert",
                heldByThumbnail.uploadAlerts.isEmpty && heldByThumbnail.messages.isEmpty, "\(heldByThumbnail)")
            let automaticPin = AppModel.routeAutomaticExport(
                [uploaded], editorOpen: false, thumbnailHoldsLink: false, preservesForeground: true)
            context.check(
                "ordinary Automatic Pin preserves foreground focus with zero modal upload alerts",
                automaticPin.uploadAlerts.isEmpty && automaticPin.messages.isEmpty, "\(automaticPin)")
            let linkMessage = UserMessage.uploadedToGitHub(url)
            let linkButtons = MessagePresenter.makeSheet(linkMessage).buttons.map(\.title)
            context.check(
                "upload alert puts OK first (Return default) and Open Link second for validated links",
                linkMessage.externalLink == url
                    && linkButtons == [String(localized: "OK"), String(localized: "Open Link")],
                "\(linkMessage) buttons=\(linkButtons)")
            let unsafeLinkMessage = UserMessage.uploadedToGitHub(URL(fileURLWithPath: "/etc/passwd"))
            context.check(
                "upload alert refuses non-web links",
                unsafeLinkMessage.externalLink == nil
                    && MessagePresenter.makeSheet(unsafeLinkMessage).buttons.count == 1,
                "\(unsafeLinkMessage)")

            // The pipeline is the one admission point for export options: refused options reach
            // the coordinator through the live exporter as an encode failure.
            let exporter = LiveExporter(store: ImageStore())
            let pixel = try E2EDrawing.image(size: CGSize(width: 4, height: 4), scale: 1) { rect in
                NSColor.gray.setFill()
                rect.fill()
            }
            let refused: [(String, ExportOptions)] = [
                ("scale", ExportOptions(format: .png, scale: 2)),
                ("quality", ExportOptions(format: .jpeg(quality: .nan), scale: 1)),
            ]
            for (label, options) in refused {
                var failure: ExportFailure?
                do {
                    _ = try await exporter.makeSnapshot(
                        ofPinned: pixel, exportID: DocumentID(), privacyEpoch: 0, options: options, date: Date())
                } catch {
                    failure = error.failure
                }
                context.check(
                    "invalid \(label) options are refused as an encode failure", failure == .encodeFailed,
                    "\(String(describing: failure))")
            }
            context.check(
                "every refused-options reason maps to the encode failure",
                [ExportOptionsError.invalidScale, .invalidQuality, .translucentJPEGBackground].allSatisfy {
                    LiveExporter.failure(for: .invalidOptions($0)) == .encodeFailed
                })

            // An alert reports one failed step of a batch whose other steps may have written: its
            // title must not say that nothing was exported (copy succeeds, save fails).
            let denials: Set<String> = ["Nothing was exported", "Nada foi exportado"]
            let failures: [ExportFailure] = [
                .busy, .renderFailed, .encodeFailed, .budgetExceeded, .clipboardFailed, .printFailed, .accessDenied,
                .destinationExists(nil), .nameTooLong, .diskFull, .volumeUnavailable, .staleDocument, .system(code: 5),
                .upload(.missingCredential),
            ]
            let titles = failures.map { "\($0): \(UserMessage.export($0).title)" }
            let denying = zip(failures, titles).filter { denials.contains(UserMessage.export($0.0).title) }
            context.check(
                "no automatic-export alert title denies the batch's earlier writes", denying.isEmpty,
                denying.map(\.1).joined(separator: "; "))
            let unknown = UserMessage.export(.upload(.completionUnknown)).title
            let checkGitHub = String(localized: "Check the GitHub upload")
            context.check(
                "an upload whose completion is unknown still asks to check GitHub", unknown == checkGitHub, unknown)

            // The editor route (R-2): a batch with one failure shows it as the editor notice, and
            // that notice must not deny the batch's earlier writes either. It says what the alert says.
            let editor = try await harness.openImported(harness.desktop, name: "feedback-routing.png")
            defer { editor.window?.close() }
            let editorDenials = denials.union(["Nothing was saved", "Nada foi salvo"])
            var denied: [String] = [], unlike: [String] = []
            for failure in failures + [.upload(.completionUnknown)] {
                editor.model.reportAutomaticExport(.failed(failure))
                let text = editor.model.notice.map(EditorStrings.message) ?? ""
                if editorDenials.contains(where: { text.contains($0) }) { denied.append("\(failure): \(text)") }
                if !text.hasPrefix(UserMessage.export(failure).title) { unlike.append("\(failure): \(text)") }
                editor.model.dismissNotice()
            }
            context.check(
                "no automatic-export editor notice denies the batch's earlier writes", denied.isEmpty,
                denied.joined(separator: "; "))
            context.check(
                "an automatic-export editor notice starts with the alert's title", unlike.isEmpty,
                unlike.joined(separator: "; "))
            // A manual export is one write: when it fails, saying nothing was saved is true and stays.
            let manual = EditorStrings.message(.exported(.failed(.diskFull)))
            context.check(
                "a failed manual save still says nothing was saved",
                manual == String(localized: "Nothing was saved: the disk is full.", table: "Editor"), manual)
            try await checkEditorSheets(harness, context)
        }

        /// Design direction "Alerts": a batch's failures about an editor the person can see are
        /// sheets on that editor's window; a hidden or closed editor's are app alerts. Closing the
        /// editor ends its sheets: an unanswered failure becomes an app alert and a pending
        /// replacement question cancels the save, so no decision path is lost.
        private static func checkEditorSheets(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let app = harness.app
            let messages = harness.messages
            let controller = try await harness.openImported(harness.desktop, name: "feedback-sheets.png")
            let window = try context.unwrap("the sheet editor has a window", controller.window)
            window.ignoresMouseEvents = true
            let batch: [ExportOutcome] = [.failed(.diskFull), .failed(.clipboardFailed)]
            func asked(since start: Int) -> [RecordingMessagePresenter.Request] {
                Array(messages.requests.dropFirst(start))
            }

            var start = messages.requests.count
            app.reportAutomaticExport(batch, from: controller.model)
            context.check(
                "a hidden editor's failures are app alerts",
                asked(since: start).map(\.isSheet) == [false, false] && window.sheets.isEmpty,
                "\(asked(since: start).map(\.isSheet)), \(window.sheets.count) sheets")

            PresenceScenarios.show(window, AppPresence.shared)
            start = messages.requests.count
            app.reportAutomaticExport(batch, from: controller.model)
            let shown = asked(since: start)
            context.check(
                "a visible editor's failures are sheets on its window, not alerts",
                shown.map(\.message)
                    == batch.compactMap { outcome in
                        if case .failed(let failure) = outcome { UserMessage.export(failure) } else { nil }
                    } && shown.allSatisfy { $0.isSheet && $0.sheetParent === window },
                "\(shown.map { "\($0.message.detail) sheet=\($0.isSheet)" })")
            let sheet = try context.unwrap(
                "the first failure is attached to the editor",
                await E2EWait.until { window.attachedSheet != nil } ? window.attachedSheet : nil)
            context.check(
                "the second failure waits behind the first", window.sheets.count == 2 && sheet.sheetParent === window,
                "\(window.sheets.count) sheets")
            let content = try context.unwrap("failure sheet content", sheet.contentView)
            let texts = EditorWindowController.all(NSTextField.self, in: content).map(\.stringValue)
            let first = UserMessage.export(.diskFull)
            context.check(
                "the sheet keeps the alert's wording", texts.contains(first.title) && texts.contains(first.detail),
                texts.joined(separator: " | "))
            await E2ESnapshot.settle(content)
            context.snapshot(content, shot: "failure-sheet")
            await context.darkCompanion(content, in: sheet, shot: "failure-sheet", surface: "failure sheet")

            let alerts = messages.alerts.count
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            let second = try context.unwrap(
                "answering the first shows the second",
                await E2EWait.until { window.attachedSheet.map { $0 !== sheet } ?? false } ? window.attachedSheet : nil)
            context.check("an answered sheet raises no alert", messages.alerts.count == alerts)

            // A collision while the second failure is open queues the replacement question.
            let collision = harness.output.workDirectory.appending(path: "feedback-sheets-collision.png")
            let original = Data("existing".utf8)
            try original.write(to: collision, options: .atomic)
            var saved: ExportOutcome?
            let save = Task { saved = await controller.saveImage(to: collision, format: .fixed(.png)) }
            context.check(
                "the replacement question waits behind the failure",
                await E2EWait.until { window.sheets.count == 2 } && window.attachedSheet === second,
                "\(window.sheets.count) sheets")
            window.close()
            context.check(
                "closing the editor turns its unanswered failure into an app alert",
                await E2EWait.until { messages.alerts.count == alerts + 1 }
                    && messages.alerts.last == UserMessage.export(.clipboardFailed),
                "\(messages.alerts.count - alerts) alerts")
            let ended = await E2EWait.until(timeout: .seconds(5)) { saved != nil }
            if !ended { save.cancel() }
            context.check(
                "closing the editor cancels its pending replacement",
                ended && saved == .canceled && (try? Data(contentsOf: collision)) == original,
                "\(String(describing: saved))")
            context.check("a closed editor keeps no sheet", window.sheets.isEmpty, "\(window.sheets.count) sheets")

            start = messages.requests.count
            app.reportAutomaticExport([.failed(.diskFull)], from: controller.model)
            context.check(
                "a closed editor's failure is an app alert", asked(since: start).map(\.isSheet) == [false],
                "\(asked(since: start).map(\.isSheet))")
        }
    }
#endif
