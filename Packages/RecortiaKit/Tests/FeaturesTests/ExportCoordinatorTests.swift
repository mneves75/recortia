import Domain
import Foundation
import MacPlatform
import Testing

@testable import Features

// Failure modes (EXP-02): render/encode failure, clipboard failure, denied folder, collision,
// disk full, unplugged volume, canceled drag, cancellation before and after commit, a snapshot
// that no longer matches the live document, and auto-export when the preference is off or no
// folder is authorized. None may produce a false success or touch a sink before commit.
@MainActor
final class ExportHarness {
    let exporter = FakeExportService()
    let clipboard = FakeClipboard()
    let files = FakeFileSink()
    let drag = FakeDragSink()
    let printer = FakePrinter()
    let folders = FakeSaveFolders()
    let clock = ManualClock()
    let settings = SettingsStore(storage: MemoryPreferenceStorage())
    let diagnostics = FakeDiagnostics()
    let coordinator: ExportCoordinator
    var session = TestFixtures.session()

    init(upload: (any GitHubUploadService)? = nil) {
        coordinator = ExportCoordinator(
            exporter: exporter, clipboard: clipboard, files: files, drag: drag, printer: printer, folders: folders,
            clock: clock, settings: settings, upload: upload, diagnostics: diagnostics)
    }

    func export(_ action: ExportAction) async -> ExportOutcome {
        await coordinator.export(action, session: session, currentSession: { [unowned self] in self.session })
    }
}

/// Counts upload requests, each made only while the coordinator's live check allows it, as the
/// real uploader does; succeeds only while its commit check still allows it.
@MainActor
private final class RecordingUpload: GitHubUploadService {
    private(set) var requests = 0

    func upload(
        _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
        isLive: @escaping @MainActor @Sendable () -> Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws(GitHubUploadFailure) -> URL {
        guard isLive() else { throw .staleDocument }
        requests += 1
        guard isCurrent() else { throw .canceled }
        return URL(fileURLWithPath: "/tmp/recortia-tests/never-uploaded.png")
    }
}

/// Runs a test's script in place of the uploader, with the coordinator's own checks.
@MainActor
private final class ScriptedUpload: GitHubUploadService {
    var script: (_ isLive: () -> Bool, _ isCurrent: () -> Bool) throws(GitHubUploadFailure) -> URL = { _, _ in
        throw .network
    }

    func upload(
        _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
        isLive: @escaping @MainActor @Sendable () -> Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws(GitHubUploadFailure) -> URL {
        try script(isLive, isCurrent)
    }
}

@Suite("ExportCoordinator (FR-07, EXP-02)")
@MainActor
struct ExportCoordinatorTests {
    let destination = URL(fileURLWithPath: "/tmp/recortia-tests/never-written.png")

    @Test(
        "Pipeline failures never touch a sink",
        arguments: [ExportFailure.budgetExceeded])
    func pipelineFailure(failure: ExportFailure) async {
        let h = ExportHarness()
        h.exporter.failure = failure
        #expect(await h.export(.copy) == .failed(failure))
        #expect(h.clipboard.writes.isEmpty)
        #expect(h.coordinator.state == .failed(failure))
    }

    @Test(
        "Sink errors map to typed export failures without a success report",
        arguments: [
            (SinkError.accessDenied, ExportFailure.accessDenied),
            (.destinationExists, .destinationExists(URL(fileURLWithPath: "/tmp/recortia-tests/never-written.png"))),
            (.diskFull, .diskFull),
            (.volumeUnavailable, .volumeUnavailable),
            (.writeFailed(code: 5), .system(code: 5)),
            (.leftover(name: ".recortia-x/stage"), .leftover(name: ".recortia-x/stage")),
        ])
    func fileSinkErrors(error: SinkError, expected: ExportFailure) async {
        let h = ExportHarness()
        h.files.error = error
        #expect(
            await h.export(.save(to: destination, format: .fixed(.png), replacing: nil)) == .failed(expected)
        )
        #expect(h.coordinator.state == .failed(expected))
    }

    @Test("A clipboard failure is reported as such")
    func clipboardFailure() async {
        let h = ExportHarness()
        h.clipboard.error = .clipboardWriteFailed
        #expect(await h.export(.copy) == .failed(.clipboardFailed))
    }

    @Test("A snapshot of an outdated revision or privacy epoch is rejected")
    func staleSnapshotRejected() async throws {
        let h = ExportHarness()
        let pending = Pending<Result<Void, ExportServiceError>>()
        h.exporter.pending = pending
        async let outcome = h.export(.copy)
        await waitFor("snapshotting") { pending.waiterCount == 1 }
        // The user adds a secure mask while the export is rendering: the privacy epoch moves.
        try h.session.addSecureMask(covering: Rect(x: 0, y: 0, width: 4, height: 4))
        pending.resolve(.success(()))
        #expect(await outcome == .failed(.staleDocument))
        #expect(h.clipboard.writes.isEmpty)
    }

    @Test("A closed document rejects its in-flight export")
    func closedDocumentRejected() async {
        let h = ExportHarness()
        let outcome = await h.coordinator.export(.copy, session: h.session, currentSession: { nil })
        #expect(outcome == .failed(.staleDocument))
        #expect(h.clipboard.writes.isEmpty)
    }

    @Test("Drag succeeds on delivery; a user-canceled drag is a cancellation")
    func dragOutcomes() async {
        let h = ExportHarness()
        #expect(await h.export(.drag) == .dragged)
        h.drag.outcome = .success(.canceledByUser)
        #expect(await h.export(.drag) == .canceled)
        h.drag.outcome = .failure(.writeFailed(code: 9))
        #expect(await h.export(.drag) == .failed(.system(code: 9)))
    }

    @Test("A delivery reported after the lease was revoked is not committed as a success")
    func deliveryAfterRevocationIsStale() async throws {
        let h = ExportHarness()
        let pending = Pending<DragDeliveryOutcome>()
        h.drag.pending = pending
        async let outcome = h.export(.drag)
        await waitFor("drag offered") { h.drag.leases.count == 1 }
        h.drag.leases.first?.revoke()
        pending.resolve(.delivered)
        #expect(await outcome == .failed(.staleDocument))
        #expect(h.drag.writtenSnapshots.isEmpty)
    }

    // Failure mode (spec review): the receiver already has the file, then an edit or Cancel
    // lands before the chip reports; the export must not be reported canceled or stale
    // (SPEC.md: cancellation after a commit reports that the action already completed).
    @Test("A drag whose file was written survives a later document change and reports success")
    func committedDragSurvivesDocumentChange() async throws {
        let h = ExportHarness()
        h.drag.pending = Pending<DragDeliveryOutcome>()
        async let outcome = h.export(.drag)
        await waitFor("drag offered") { h.drag.leases.count == 1 }
        let lease = try #require(h.drag.leases.first)
        #expect(lease.whileValid { true } == true, "the receiver's write commits the lease")
        h.coordinator.invalidatePendingDrag(documentID: h.session.document.id)
        #expect(!lease.isRevoked, "a committed lease cannot be revoked")
        #expect(await outcome == .dragged)
    }

    @Test("Cancel after the drag's file was written reports that it already completed")
    func cancelAfterCommittedDrag() async throws {
        let h = ExportHarness()
        h.drag.pending = Pending<DragDeliveryOutcome>()
        async let outcome = h.export(.drag)
        await waitFor("drag offered") { h.drag.leases.count == 1 }
        _ = h.drag.leases.first?.whileValid { true }
        h.coordinator.cancel()
        #expect(await outcome == .alreadyCompleted(.dragged))
    }

    // Failure mode: Cancel, or closing the chip, came while a receiver was still writing. The export
    // reported "canceled" and the file appeared afterwards.
    @Test("A receiver still writing when the offer ends decides the outcome", arguments: [true, false])
    func writeInProgressDecidesOutcome(writes: Bool) async throws {
        let h = ExportHarness()
        h.drag.pending = Pending<DragDeliveryOutcome>()
        async let outcome = h.export(.drag)
        await waitFor("drag offered") { h.drag.leases.count == 1 }
        let lease = try #require(h.drag.leases.first)
        let finish = DispatchSemaphore(value: 0)
        await withCheckedContinuation { started in
            Thread {
                _ = try? lease.whileValid { () throws -> Void in
                    started.resume()
                    finish.wait()
                    if !writes { throw TestError() }
                }
            }.start()
        }
        h.coordinator.cancel()
        await drain()
        finish.signal()
        #expect(await outcome == (writes ? .alreadyCompleted(.dragged) : .canceled))
    }

    // Failure mode (security run-2): a chip closed or delivered left its lease valid, so a file
    // promise already handed to a receiver could write the old snapshot after a later redaction.
    @Test(
        "An offer that ends without a write revokes its lease",
        arguments: [
            DragDeliveryOutcome.canceledByUser, .delivered,
        ])
    func endedOfferRevokesLease(outcome: DragDeliveryOutcome) async throws {
        let h = ExportHarness()
        let pending = Pending<DragDeliveryOutcome>()
        h.drag.pending = pending
        h.drag.commitOnDelivery = false  // a receiver that never asked for the file
        async let result = h.export(.drag)
        await waitFor("drag offered") { h.drag.leases.count == 1 }
        pending.resolve(outcome)
        _ = await result
        #expect(h.drag.leases.first?.isRevoked == true, "an outstanding promise could still write")
    }

    @Test("Automatic copy and save do nothing while the preferences are off (default)")
    func automaticExportsOffByDefault() async {
        let h = ExportHarness()
        let outcomes = await h.coordinator.runAutomaticExports(
            h.coordinator.automaticExportPlan(), for: h.session, currentSession: { h.session })
        #expect(outcomes.isEmpty)
        #expect(h.exporter.snapshotCount == 0)
        #expect(h.clipboard.writes.isEmpty)
    }

    @Test("Automatic copy and save run only when enabled; save needs an authorized folder")
    func automaticExportsWhenEnabled() async {
        let h = ExportHarness()
        // A chosen folder that no longer resolves fails the save; it never falls back elsewhere.
        h.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1, 2, 3])
        }
        var outcomes = await h.coordinator.runAutomaticExports(
            h.coordinator.automaticExportPlan(), for: h.session, currentSession: { h.session })
        #expect(outcomes == [.copied, .failed(.accessDenied)])
        #expect(h.files.uniqueSaves.isEmpty && h.files.saves.isEmpty)

        let folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder", isDirectory: true)
        h.folders.folder = folder
        outcomes = await h.coordinator.runAutomaticExports(
            h.coordinator.automaticExportPlan(), for: h.session, currentSession: { h.session })
        #expect(outcomes.count == 2)
        #expect(h.files.uniqueSaves.map(\.folder) == [folder])
    }

    @Test("Folder saves use the preferred format; Copy always publishes PNG only")
    func exportOptionsFromPreferences() async {
        let h = ExportHarness()
        h.settings.update {
            $0.defaultExportFormat = .jpeg
            $0.jpegQuality = 0.5
        }
        _ = await h.export(.saveToFolder(destination.deletingLastPathComponent()))
        #expect(h.files.uniqueSaves.first?.snapshot.format == .jpeg(quality: 0.5))
        _ = await h.export(.copy)
        #expect(h.clipboard.writes.first?.format == .png)
    }

    @Test("Canceling automatic copy cancels the whole batch before save")
    func cancelAutomaticBatch() async {
        let h = ExportHarness()
        h.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        h.folders.folder = destination.deletingLastPathComponent()
        let pending = Pending<Result<Void, ExportServiceError>>()
        h.exporter.pending = pending
        let plan = h.coordinator.automaticExportPlan()
        let running = Task {
            await h.coordinator.runAutomaticExports(plan, for: h.session, currentSession: { h.session })
        }
        await waitFor("automatic copy rendering") { pending.waiterCount == 1 }
        h.coordinator.cancel()
        // Subsequent snapshots must not wait here: that would hide a canceled-batch regression.
        h.exporter.pending = nil
        pending.resolve(.success(()))
        #expect(await running.value == [.canceled])
        #expect(h.exporter.snapshotCount == 1)
        #expect(h.clipboard.writes.isEmpty)
        #expect(h.files.uniqueSaves.isEmpty)
    }

    @Test("Turning automatic copy or save off, or changing the save folder, during the render stops that write")
    func automaticExportsRecheckPreferences() async {
        let h = ExportHarness()
        h.settings.update { $0.autoCopy = true }
        let copyRender = Pending<Result<Void, ExportServiceError>>()
        h.exporter.pending = copyRender
        let plan = h.coordinator.automaticExportPlan()
        let copyRun = Task {
            await h.coordinator.runAutomaticExports(plan, for: h.session, currentSession: { h.session })
        }
        await waitFor("automatic copy rendering") { copyRender.waiterCount == 1 }
        h.settings.update { $0.autoCopy = false }
        copyRender.resolve(.success(()))
        #expect(await copyRun.value == [.canceled])
        #expect(h.clipboard.writes.isEmpty)

        h.settings.update {
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        let folder = destination.deletingLastPathComponent()
        h.folders.folder = folder
        func saveWhileRendering(_ change: () -> Void) async -> [ExportOutcome] {
            let render = Pending<Result<Void, ExportServiceError>>()
            h.exporter.pending = render
            let plan = h.coordinator.automaticExportPlan()
            let run = Task {
                await h.coordinator.runAutomaticExports(plan, for: h.session, currentSession: { h.session })
            }
            await waitFor("automatic save rendering") { render.waiterCount == 1 }
            change()
            render.resolve(.success(()))
            return await run.value
        }
        // The folder moved: its renewed bookmark still resolves to the authorized folder.
        _ = await saveWhileRendering { h.settings.update { $0.preferredSaveFolderBookmark = Data([2]) } }
        #expect(h.files.uniqueSaves.map(\.folder) == [folder])
        // The user chose another folder: the pending save does not go to the old one.
        let outcomes = await saveWhileRendering {
            h.settings.update { $0.preferredSaveFolderBookmark = Data([3]) }
            h.folders.folder = folder.appendingPathComponent("other", isDirectory: true)
        }
        #expect(outcomes == [.canceled])
        #expect(h.files.uniqueSaves.count == 1)
        let offOutcomes = await saveWhileRendering { h.settings.update { $0.autoSave = false } }
        #expect(offOutcomes == [.canceled])
        #expect(h.files.uniqueSaves.count == 1)
    }

    /// Runs an automatic batch whose copy step waits at the render, applies `change` there, and
    /// lets the batch finish without any later step waiting.
    private func batchChangingDuringCopy(_ h: ExportHarness, _ change: () -> Void) async -> [ExportOutcome] {
        let copyRender = Pending<Result<Void, ExportServiceError>>()
        h.exporter.pending = copyRender
        let plan = h.coordinator.automaticExportPlan()
        let run = Task { await h.coordinator.runAutomaticExports(plan, for: h.session, currentSession: { h.session }) }
        await waitFor("automatic copy rendering") { copyRender.waiterCount == 1 }
        change()
        h.exporter.pending = nil
        copyRender.resolve(.success(()))
        return await run.value
    }

    @Test("Turning automatic save or upload on while the copy renders applies to the next capture only")
    func automaticBatchFreezesItsActions() async {
        let upload = RecordingUpload()
        let h = ExportHarness(upload: upload)
        let folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        h.folders.folder = folder
        h.settings.update {
            $0.autoCopy = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        let outcomes = await batchChangingDuringCopy(h) {
            h.settings.update {
                $0.autoSave = true
                $0.githubUpload = GitHubUploadPreferences(
                    destination: GitHubDestination(owner: "synthetic", repository: "private-fixtures"),
                    automatic: true)
            }
        }
        #expect(outcomes == [.copied])
        #expect(h.files.uniqueSaves.isEmpty && h.files.saves.isEmpty, "a capture taken with saving off was saved")
        #expect(upload.requests == 0, "a capture taken with upload off was sent")
    }

    @Test("Changing the save folder while the copy renders never saves this capture to the new folder")
    func automaticBatchFreezesItsFolder() async {
        let h = ExportHarness()
        let folderA = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        let folderB = URL(fileURLWithPath: "/tmp/recortia-tests/folder-b", isDirectory: true)
        h.folders.folder = folderA
        h.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        let outcomes = await batchChangingDuringCopy(h) {
            h.settings.update { $0.preferredSaveFolderBookmark = Data([2]) }
            h.folders.folder = folderB
        }
        #expect(!h.files.uniqueSaves.contains { $0.folder == folderB }, "saved to a folder chosen after the capture")
        // Folder A is no longer the chosen folder, so it is not allowed either.
        #expect(h.files.uniqueSaves.isEmpty)
        #expect(outcomes == [.copied])
    }

    // Failure mode (review R2-D05): an ejected volume made the save vanish from the batch with no
    // failure, because "not reachable" was treated like "setting changed".
    @Test("An unchanged save folder that stops resolving reports a failure, never a silent skip")
    func automaticSaveReportsAnUnreachableFolder() async {
        let h = ExportHarness()
        let folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        h.folders.folder = folder
        h.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        // Unreachable before the save step starts.
        let beforeStep = await batchChangingDuringCopy(h) { h.folders.folder = nil }
        #expect(beforeStep == [.copied, .failed(.accessDenied)])

        // Unreachable while the save itself renders.
        h.folders.folder = folder
        h.settings.update { $0.autoCopy = false }
        let render = Pending<Result<Void, ExportServiceError>>()
        h.exporter.pending = render
        let plan = h.coordinator.automaticExportPlan()
        let run = Task { await h.coordinator.runAutomaticExports(plan, for: h.session, currentSession: { h.session }) }
        await waitFor("automatic save rendering") { render.waiterCount == 1 }
        h.folders.folder = nil
        render.resolve(.success(()))
        #expect(await run.value == [.failed(.accessDenied)])
        #expect(h.files.uniqueSaves.isEmpty && h.files.saves.isEmpty)
    }

    // Failure mode (cross-review of R2-D05): choosing another folder that is unreachable was
    // reported as a failure of the original save; a new choice is a revocation, never a failure.
    @Test("Choosing another, unreachable folder while the copy renders skips this capture's save silently")
    func automaticSaveToANewlyChosenUnreachableFolderIsRevoked() async throws {
        let h = ExportHarness()
        h.folders.folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        h.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        let chosen = FileManager.default.temporaryDirectory.appending(path: "recortia-folder-b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: chosen) }
        let outcomes = await batchChangingDuringCopy(h) {
            try? h.settings.chooseAutomaticSaveFolder { chosen }
            h.folders.folder = nil  // the new folder does not resolve
        }
        #expect(outcomes == [.copied])
        #expect(h.files.uniqueSaves.isEmpty && h.files.saves.isEmpty)
    }

    // Failure mode (cross-review, EXP-03): a copy turned off before its step still rendered and
    // could report a render failure for a step the person no longer wanted.
    @Test("Automatic copy turned off before its step starts does not render")
    func automaticCopyRechecksBeforeRendering() async {
        let h = ExportHarness()
        h.settings.update { $0.autoCopy = true }
        let outcomes = await batchChangedBeforeItStarts(h) { h.settings.update { $0.autoCopy = false } }
        #expect(outcomes.isEmpty)
        #expect(h.exporter.snapshotCount == 0)
    }

    // Failure mode (cross-review, NET-01): revoking and re-enabling the same destination left the
    // old batch's consent identity stale, yet its upload still reached the service (lookups).
    @Test("An upload whose consent was renewed meanwhile never reaches the upload service")
    func automaticUploadNeedsTheLiveConsent() async {
        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        func renewConsent(_ h: ExportHarness) {
            h.settings.update { $0.githubUpload?.automatic = false }
            h.settings.update { $0.githubUpload?.automatic = true }
        }
        // Renewed before the upload step starts.
        let upload = RecordingUpload()
        let h = ExportHarness(upload: upload)
        h.settings.update {
            $0.autoCopy = true
            $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true)
        }
        #expect(await batchChangingDuringCopy(h) { renewConsent(h) } == [.copied])
        #expect(upload.requests == 0, "a stale batch reached the upload service before its step")

        // Renewed while the upload's own snapshot renders.
        h.settings.update { $0.autoCopy = false }
        let render = Pending<Result<Void, ExportServiceError>>()
        h.exporter.pending = render
        let plan = h.coordinator.automaticExportPlan()
        let run = Task { await h.coordinator.runAutomaticExports(plan, for: h.session, currentSession: { h.session }) }
        await waitFor("upload rendering") { render.waiterCount == 1 }
        renewConsent(h)
        render.resolve(.success(()))
        _ = await run.value
        #expect(upload.requests == 0, "a stale batch reached the upload service after its render")
    }

    // R2-D07 (program 2026-11): the step's consent check ran synchronously, then the upload ran in
    // a new task; a Settings change already queued on the main actor ran in between, and the
    // upload still made its authenticated lookups.
    @Test("Consent renewed after the upload step's check but before its task runs sends no request, silently")
    func consentRenewedBeforeTheUploadTaskRunsSendsNothing() async {
        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        let upload = RecordingUpload()
        let h = ExportHarness(upload: upload)
        h.settings.update { $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true) }
        let plan = h.coordinator.automaticExportPlan()
        let consentBefore = h.settings.githubUploadConsentID
        var queued = false
        let session = h.session
        let outcomes = await h.coordinator.runAutomaticExports(
            plan, for: session,
            currentSession: {
                // First called by the freshness check after the render, before the step's
                // consent guard: queue a revoke-and-re-enable as Settings would.
                if !queued {
                    queued = true
                    Task { @MainActor in
                        h.settings.update { $0.githubUpload?.automatic = false }
                        h.settings.update { $0.githubUpload?.automatic = true }
                    }
                }
                return session
            })
        #expect(queued && h.settings.githubUploadConsentID != consentBefore, "control: consent was never renewed")
        #expect(upload.requests == 0, "a request was sent for consent that was no longer live")
        // Revoking consent is the person's own action, not a failure to report.
        #expect(outcomes == [.canceled])
    }

    enum Revocation: String, CaseIterable, Sendable {
        /// Upload turned off while a lookup runs; the lookup then fails (a 403, a timeout).
        case duringLookup
        /// Upload turned off after the image request started.
        case afterImageRequest
        /// Nothing revoked: the lookup's failure is reported.
        case none
    }

    // R10 (adversarial review of T1a): turning upload off while a lookup ran, then that lookup
    // failing, reported an upload failure the person had opted out of.
    @Test(
        "A failure after the person revoked consent is silent before the image request, reported after",
        arguments: Revocation.allCases)
    func failureAfterRevocation(revocation: Revocation) async {
        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        let upload = ScriptedUpload()
        let h = ExportHarness(upload: upload)
        h.settings.update { $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true) }
        upload.script = { isLive, isCurrent throws(GitHubUploadFailure) in
            guard isLive() else { throw .staleDocument }
            switch revocation {
            case .duringLookup:
                h.settings.update { $0.githubUpload?.automatic = false }
                throw .accessDenied
            case .afterImageRequest:
                guard isCurrent() else { throw .staleDocument }
                h.settings.update { $0.githubUpload?.automatic = false }
                throw .completionUnknown
            case .none:
                throw .accessDenied
            }
        }
        let plan = h.coordinator.automaticExportPlan()
        let session = h.session
        let outcomes = await h.coordinator.runAutomaticExports(plan, for: session, currentSession: { session })
        switch revocation {
        case .duringLookup: #expect(outcomes == [.canceled])
        case .afterImageRequest: #expect(outcomes == [.failed(.upload(.completionUnknown))])
        case .none: #expect(outcomes == [.failed(.upload(.accessDenied))])
        }
    }

    @Test("A document that changes before the upload's first request still fails the upload visibly")
    func documentChangedBeforeTheUploadTaskRunsFails() async {
        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        let upload = RecordingUpload()
        let h = ExportHarness(upload: upload)
        h.settings.update { $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true) }
        let plan = h.coordinator.automaticExportPlan()
        let session = h.session
        let edited = TestFixtures.session()
        var calls = 0
        let outcomes = await h.coordinator.runAutomaticExports(
            plan, for: session,
            currentSession: {
                // Current for the post-render freshness check, then another document.
                calls += 1
                return calls == 1 ? session : edited
            })
        #expect(calls > 1, "control: the upload never rechecked the document")
        #expect(upload.requests == 0)
        #expect(outcomes == [.failed(.upload(.staleDocument))])
    }

    @Test("Turning automatic save off while the copy renders still writes nothing")
    func automaticBatchStillStopsARevokedSave() async {
        let h = ExportHarness()
        h.folders.folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        h.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        let outcomes = await batchChangingDuringCopy(h) { h.settings.update { $0.autoSave = false } }
        #expect(outcomes == [.copied])
        #expect(h.exporter.snapshotCount == 1, "a save turned off before its step still rendered")
        #expect(h.files.uniqueSaves.isEmpty && h.files.saves.isEmpty)
    }

    @Test("Turning automatic upload off, or changing its repository, while the copy renders sends nothing")
    func automaticBatchStillStopsARevokedUpload() async {
        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        let changes: [(String, (inout Preferences) -> Void)] = [
            ("off", { $0.githubUpload?.automatic = false }),
            (
                "other repository",
                { $0.githubUpload?.destination = GitHubDestination(owner: "synthetic", repository: "other") }
            ),
        ]
        for (label, change) in changes {
            let upload = RecordingUpload()
            let h = ExportHarness(upload: upload)
            h.settings.update {
                $0.autoCopy = true
                $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true)
            }
            let outcomes = await batchChangingDuringCopy(h) { h.settings.update(change) }
            #expect(outcomes == [.copied], "\(label)")
            #expect(upload.requests == 0, "\(label): the upload was requested")
            #expect(h.exporter.snapshotCount == 1, "\(label): a revoked upload still rendered")
        }
    }

    /// Decides the batch from the settings, as `AppModel` does when the capture completes, then
    /// applies `change` (a main-actor job queued before the batch's task runs) and runs it.
    private func batchChangedBeforeItStarts(_ h: ExportHarness, _ change: () -> Void) async -> [ExportOutcome] {
        let plan = h.coordinator.automaticExportPlan()
        change()
        return await h.coordinator.runAutomaticExports(plan, for: h.session, currentSession: { h.session })
    }

    @Test("Automatic save turned on, with a folder chosen, after the capture writes no file for it")
    func batchDecidedAtCaptureIgnoresALaterSave() async {
        let h = ExportHarness()
        h.settings.update { $0.autoCopy = true }
        let outcomes = await batchChangedBeforeItStarts(h) {
            h.settings.update {
                $0.autoSave = true
                $0.preferredSaveFolderBookmark = Data([1])
            }
            h.folders.folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        }
        #expect(outcomes == [.copied])
        #expect(h.files.uniqueSaves.isEmpty && h.files.saves.isEmpty, "a capture taken with saving off was saved")
        #expect(h.exporter.snapshotCount == 1)
    }

    @Test("A folder chosen after the capture never receives it; the capture's folder only while still allowed")
    func batchDecidedAtCaptureKeepsItsFolder() async {
        let folderA = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        let folderB = URL(fileURLWithPath: "/tmp/recortia-tests/folder-b", isDirectory: true)
        func harness() -> ExportHarness {
            let h = ExportHarness()
            h.folders.folder = folderA
            h.settings.update {
                $0.autoSave = true
                $0.preferredSaveFolderBookmark = Data([1])
            }
            return h
        }
        let changed = harness()
        let outcomes = await batchChangedBeforeItStarts(changed) {
            changed.settings.update { $0.preferredSaveFolderBookmark = Data([2]) }
            changed.folders.folder = folderB
        }
        #expect(!changed.files.uniqueSaves.contains { $0.folder == folderB }, "saved to a folder chosen later")
        #expect(changed.files.uniqueSaves.isEmpty, "folder A is no longer chosen, so it is not allowed")
        #expect(outcomes.isEmpty)
        // The folder moved: its renewed bookmark still resolves to A, which stays allowed.
        let moved = harness()
        _ = await batchChangedBeforeItStarts(moved) {
            moved.settings.update { $0.preferredSaveFolderBookmark = Data([2]) }
        }
        #expect(moved.files.uniqueSaves.map(\.folder) == [folderA])
    }

    @Test("Automatic upload turned on after the capture sends nothing for it")
    func batchDecidedAtCaptureIgnoresALaterUpload() async {
        let upload = RecordingUpload()
        let h = ExportHarness(upload: upload)
        h.settings.update { $0.autoCopy = true }
        let outcomes = await batchChangedBeforeItStarts(h) {
            h.settings.update {
                $0.githubUpload = GitHubUploadPreferences(
                    destination: GitHubDestination(owner: "synthetic", repository: "private-fixtures"),
                    automatic: true)
            }
        }
        #expect(outcomes == [.copied])
        #expect(upload.requests == 0, "a capture taken with upload off was sent")
    }

    @Test("Automatic save turned off after the capture still writes nothing")
    func batchDecidedAtCaptureStillStopsARevokedSave() async {
        let h = ExportHarness()
        h.folders.folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder-a", isDirectory: true)
        h.settings.update {
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        let outcomes = await batchChangedBeforeItStarts(h) { h.settings.update { $0.autoSave = false } }
        #expect(outcomes.isEmpty)
        #expect(h.exporter.snapshotCount == 0, "a save turned off before its step still rendered")
        #expect(h.files.uniqueSaves.isEmpty && h.files.saves.isEmpty)
    }

    @Test("Automatic file naming strips only known image extensions and preserves non-image dot suffixes")
    func namedPreservesNonImageDotSuffixes() {
        let cases: [(String, ExportFormat, String)] = [
            ("/tmp/report.v2", .png, "/tmp/report.v2.png"),
            ("/tmp/release.0.16.0", .jpeg(quality: 0.9), "/tmp/release.0.16.0.jpg"),
            ("/tmp/notes.txt", .heic(quality: 0.8), "/tmp/notes.txt.heic"),
            ("/tmp/archive.v2.PNG", .jpeg(quality: 0.9), "/tmp/archive.v2.jpg"),
            ("/tmp/photo.JPEG", .heic(quality: 0.8), "/tmp/photo.heic"),
            ("/tmp/photo.JPEG", .jpeg(quality: 0.9), "/tmp/photo.JPEG"),
            ("/tmp/photo.HEIC", .png, "/tmp/photo.png"),
            ("/tmp/photo.jpg", .jpeg(quality: 0.9), "/tmp/photo.jpg"),
            ("/tmp/plain", .png, "/tmp/plain.png"),
        ]
        for (input, format, expected) in cases {
            let actual = ExportCoordinator.named(URL(fileURLWithPath: input), for: format).path
            #expect(actual == expected, "\(input) for \(format) -> \(actual)")
        }
    }

    @Test("Canceling the caller Task propagates cancellation to the snapshot task (SEC-21)")
    func callerTaskCancellationCancelsSnapshotTask() async {
        let h = ExportHarness()
        let pending = Pending<Result<Void, ExportServiceError>>()
        h.exporter.pending = pending
        let caller = Task { await h.export(.copy) }
        await waitFor("snapshot started") { pending.waiterCount == 1 }
        caller.cancel()
        pending.resolve(.success(()))
        #expect(await caller.value == .canceled)
        #expect(h.exporter.snapshotCancellationCount == 1)
        #expect(h.clipboard.writes.isEmpty)
    }

    @Test("Canceling the caller Task propagates cancellation to an in-flight GitHub upload task (SEC-21)")
    func callerTaskCancellationCancelsUploadTask() async {
        @MainActor
        final class SuspendingUpload: GitHubUploadService {
            let lookupPending = Pending<Void>()
            private(set) var sawTaskCancellation = false
            private(set) var isLiveAfterResume = true
            private(set) var putCount = 0

            func upload(
                _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
                isLive: @escaping @MainActor @Sendable () -> Bool,
                isCurrent: @escaping @MainActor @Sendable () -> Bool
            ) async throws(GitHubUploadFailure) -> URL {
                guard isLive() else { throw .staleDocument }
                await lookupPending.wait()
                sawTaskCancellation = Task.isCancelled
                isLiveAfterResume = isLive()
                guard !Task.isCancelled else { throw .canceled }
                guard isLiveAfterResume, isCurrent() else { throw .staleDocument }
                putCount += 1
                return URL(fileURLWithPath: "/tmp/recortia-tests/never-uploaded.png")
            }
        }

        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        let upload = SuspendingUpload()
        let h = ExportHarness(upload: upload)
        h.settings.update { $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true) }
        let caller = Task { await h.export(.upload(to: destination, intent: UUID())) }
        await waitFor("lookup started") { upload.lookupPending.waiterCount == 1 }
        caller.cancel()
        upload.lookupPending.resolve(())
        #expect(await caller.value == .canceled)
        #expect(upload.sawTaskCancellation)
        #expect(!upload.isLiveAfterResume)
        #expect(upload.putCount == 0)
    }

    @Test(
        "Canceling an automatic export batch after the upload PUT commits preserves .completionUnknown (ADR-006)"
    )
    func callerTaskCancellationAfterCommitPreservesCompletionUnknown() async {
        @MainActor
        final class PostCommitSuspendingUpload: GitHubUploadService {
            let putPending = Pending<Void>()

            func upload(
                _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
                isLive: @escaping @MainActor @Sendable () -> Bool,
                isCurrent: @escaping @MainActor @Sendable () -> Bool
            ) async throws(GitHubUploadFailure) -> URL {
                guard isLive(), isCurrent() else { throw .staleDocument }
                await putPending.wait()
                if Task.isCancelled { throw .completionUnknown }
                return URL(fileURLWithPath: "/tmp/recortia-tests/never-uploaded.png")
            }
        }

        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        let upload = PostCommitSuspendingUpload()
        let h = ExportHarness(upload: upload)
        h.settings.update { $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true) }
        let plan = h.coordinator.automaticExportPlan()
        let session = h.session
        let batch = Task {
            await h.coordinator.runAutomaticExports(plan, for: session, currentSession: { session })
        }
        await waitFor("PUT in flight") { upload.putPending.waiterCount == 1 }
        // Mirrors AppModel `.screenLocked` canceling a batch whose PUT already committed.
        batch.cancel()
        h.coordinator.cancel()
        upload.putPending.resolve(())
        #expect(await batch.value == [.failed(.upload(.completionUnknown))])
    }

    @Test("Multi-step automatic batch reuses identical immutable snapshots while rechecking staleness (H13)")
    func automaticBatchReusesMatchingSnapshots() async throws {
        let destination = GitHubDestination(owner: "synthetic", repository: "private-fixtures")
        let folder = URL(fileURLWithPath: "/tmp/recortia-tests/folder-h13", isDirectory: true)

        // PNG default: Copy, Save, and Upload all share identical ExportOptions -> 1 snapshot rendered.
        let uploadPNG = RecordingUpload()
        let png = ExportHarness(upload: uploadPNG)
        png.folders.folder = folder
        png.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
            $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true)
        }
        let pngOutcomes = await png.coordinator.runAutomaticExports(
            png.coordinator.automaticExportPlan(), for: png.session, currentSession: { png.session })
        #expect(pngOutcomes.count == 3)
        #expect(png.exporter.snapshotCount == 1)
        #expect(png.clipboard.writes.count == 1)
        #expect(png.files.uniqueSaves.count == 1)
        #expect(uploadPNG.requests == 1)

        // JPEG preference: Copy renders PNG, Save renders JPEG, Upload reuses JPEG -> 2 snapshots.
        let uploadJPEG = RecordingUpload()
        let jpeg = ExportHarness(upload: uploadJPEG)
        jpeg.folders.folder = folder
        jpeg.settings.update {
            $0.defaultExportFormat = .jpeg
            $0.jpegQuality = 0.8
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
            $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true)
        }
        let jpegOutcomes = await jpeg.coordinator.runAutomaticExports(
            jpeg.coordinator.automaticExportPlan(), for: jpeg.session, currentSession: { jpeg.session })
        #expect(jpegOutcomes.count == 3)
        #expect(jpeg.exporter.snapshotCount == 2)
        #expect(jpeg.clipboard.writes.first?.format == .png)
        #expect(jpeg.files.uniqueSaves.first?.snapshot.format == .jpeg(quality: 0.8))
        #expect(uploadJPEG.requests == 1)

        // Stale document between Copy and Save must still refuse Save even when cached snapshot exists.
        let stale = ExportHarness()
        stale.folders.folder = folder
        stale.settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data([1])
        }
        var current = stale.session
        var reads = 0
        let staleOutcomes = await stale.coordinator.runAutomaticExports(
            stale.coordinator.automaticExportPlan(), for: stale.session,
            currentSession: {
                reads += 1
                if reads == 2 {
                    _ = try? current.addSecureMask(covering: Rect(x: 0, y: 0, width: 4, height: 4))
                }
                return current
            })
        #expect(staleOutcomes == [.copied, .failed(.staleDocument)])
        #expect(stale.exporter.snapshotCount == 1)
        #expect(stale.files.uniqueSaves.isEmpty)
    }

}
