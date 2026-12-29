import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Observation

public enum ExportAction: Hashable, Sendable {
    /// Copy Image: always a sanitized PNG only (FR-07).
    case copy
    /// Save to a user-chosen URL in the format its save panel named, so the bytes match the
    /// extension even if the preference changed meanwhile; under Automatic the file takes the
    /// extension of the format chosen. `replacing` is the file the person agreed to replace, as
    /// the collision named it; only that exact file is overwritten.
    case save(to: URL, format: ExportFormatChoice, replacing: URL?)
    /// Save with a collision-free name into a previously authorized folder.
    case saveToFolder(URL)
    case drag
    case upload(to: GitHubDestination, intent: UUID)
    /// Print (B-9a): the sanitized PNG, handed to the system print panel like a Copy.
    case print
}

/// Only the prepared file's metadata crosses into the destination picker.
public struct OptimizedSaveDetails: Sendable {
    public let format: ExportFormat
    public let pixelSize: PixelSize
    public let byteCount: Int
    public let suggestedFilename: String
    public let preferredFolder: URL?
}

/// Dialogs must close and return when their presenting task is canceled.
public struct OptimizedSaveDialogs {
    let chooseDestination: @MainActor (OptimizedSaveDetails) async -> URL?
    let confirmReplacement: @MainActor (URL) async -> Bool

    public init(
        chooseDestination: @escaping @MainActor (OptimizedSaveDetails) async -> URL?,
        confirmReplacement: @escaping @MainActor (URL) async -> Bool
    ) {
        self.chooseDestination = chooseDestination
        self.confirmReplacement = confirmReplacement
    }
}

public enum ExportOutcome: Hashable, Sendable {
    case copied
    /// The print panel shows the snapshot; the person may still cancel there, so the document
    /// still counts as unexported.
    case printed
    case saved(URL)
    case dragged
    case uploaded(URL)
    /// Cancel arrived after the write was committed; the action happened and cannot be retracted.
    indirect case alreadyCompleted(ExportOutcome)
    case canceled
    case failed(ExportFailure)
    /// Another export is running; nothing was done.
    case rejectedBusy

    public var uploadedURL: URL? {
        switch self {
        case .uploaded(let url): url
        case .alreadyCompleted(let outcome): outcome.uploadedURL
        default: nil
        }
    }

    public var didWrite: Bool {
        switch self {
        case .copied, .saved, .dragged, .uploaded, .alreadyCompleted: true
        case .printed, .canceled, .failed, .rejectedBusy: false
        }
    }
}

/// What one automatic batch does (R-3), decided synchronously when its capture completes. A step
/// turned on or a folder chosen afterwards applies to the next capture; turning a step off still
/// stops it, because each step also checks the live settings when it starts and after its render.
public struct AutomaticExportPlan: Hashable, Sendable {
    enum Save: Hashable, Sendable {
        case folder(URL)
        /// Automatic save was on, but its folder no longer resolves: the batch reports that.
        case folderUnavailable
    }

    let copy: Bool
    let save: Save?
    /// `SettingsStore.saveFolderSelection` at capture: a later choice of folder revokes the save.
    let saveFolderSelection: Int
    let upload: GitHubDestination?
    let uploadConsentID: UUID

    public var isEmpty: Bool { !copy && save == nil && upload == nil }
}

/// The live check an automatic step makes when it starts and again after its render (EXP-03).
enum AutomaticStepCheck: Hashable, Sendable {
    case allowed
    /// The person turned the step off or chose another destination: skipped without a message.
    case revoked
    /// The step is still wanted but cannot run, such as a save folder that stopped resolving.
    case failed(ExportFailure)
}

/// Drives `ExportState` for Copy, Save, Drag, Print and GitHub upload (FR-07, EXP-02, NET-01).
///
/// Order: take an immutable snapshot through the export pipeline, verify that it still matches
/// the live document (revision and privacy epoch), then commit to exactly one sink. The pipeline
/// performs sanitizing, rendering, and encoding in one call, so the state reports `.rendering`
/// while it runs and `.encoding` once the encoded bytes are verified. Success is reported only
/// after the sink returns. Cancel before the commit leaves every sink untouched; a confirmed
/// write that a cancel reached reports `.alreadyCompleted`, while an interrupted upload can leave
/// its completion unknown. A drag stays uncommitted until a receiver writes the promised file, so
/// a drag the user abandons is a plain cancellation. `specs/tla/ExportLifecycle.tla` and
/// `DragOffer.tla` describe every step.
@MainActor
@Observable
public final class ExportCoordinator {
    private struct Operation {
        let id = UUID()
        let documentID: DocumentID
        var isCanceled = false
    }

    /// The automatic exports of one capture, one operation after another.
    private struct Batch {
        let documentID: DocumentID
        var isCanceled = false
    }

    private struct DragOffer {
        let documentID: DocumentID
        let lease: ExportLease
        /// Off once a change or a cancel took the offer back.
        var isOpen = true
    }

    public private(set) var state: ExportState?
    private var operation: Operation?
    @ObservationIgnored private var batch: Batch?
    @ObservationIgnored private var dragOffer: DragOffer?

    @ObservationIgnored private let exporter: any ExportService
    @ObservationIgnored private let clipboard: any ClipboardSinkService
    @ObservationIgnored private let files: any FileSinkService
    @ObservationIgnored private let drag: any DragSinkService
    @ObservationIgnored private let printer: any PrintSinkService
    @ObservationIgnored private let folders: any SaveFolderService
    @ObservationIgnored private let clock: any FeatureClock
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let upload: (any GitHubUploadService)?
    @ObservationIgnored private let diagnostics: (any DiagnosticsSink)?
    @ObservationIgnored private var snapshotTask: Task<ShareSnapshot, any Error>?
    @ObservationIgnored private var carouselTask: Task<[ShareSnapshot], any Error>?
    /// Permission for each capture's Library copy (ADR-015), held from the capture until its file
    /// is written. Every editor reports a change or a close by document, so the editor of a
    /// thumbnail or a pin withdraws it like the capture's own.
    @ObservationIgnored private var libraryCopies: [DocumentID: ExportLease] = [:]
    /// What `afterLibraryCopy` holds back until that document's copy ends.
    @ObservationIgnored private var heldForLibraryCopy: [DocumentID: [() -> Void]] = [:]
    @ObservationIgnored private var dismissDialog: (() -> Void)?
    @ObservationIgnored private var uploadTask: Task<URL, any Error>?

    private enum Request {
        case action(ExportAction)
        case optimizedSave(OptimizedSaveDialogs)
    }

    public init(
        exporter: any ExportService, clipboard: any ClipboardSinkService, files: any FileSinkService,
        drag: any DragSinkService, printer: any PrintSinkService,
        folders: any SaveFolderService, clock: any FeatureClock, settings: SettingsStore,
        upload: (any GitHubUploadService)? = nil, diagnostics: (any DiagnosticsSink)? = nil
    ) {
        self.exporter = exporter
        self.clipboard = clipboard
        self.files = files
        self.drag = drag
        self.printer = printer
        self.folders = folders
        self.clock = clock
        self.settings = settings
        self.upload = upload
        self.diagnostics = diagnostics
        settings.onLibraryWithdrawn = { [weak self] in self?.revokeLibraryCopies() }
    }

    public var isBusy: Bool { operation != nil }

    /// Whether the running export belongs to `documentID`; each editor shows and cancels only its own.
    public func isBusy(documentID: DocumentID) -> Bool { operation?.documentID == documentID }

    /// The person or the caller canceled the running export.
    private var isCanceled: Bool { operation?.isCanceled == true || Task.isCancelled }

    /// Exports `session` through one sink. `currentSession` returns the live session (nil once
    /// its editor closed) and is consulted after the snapshot, before anything is committed.
    public func export(
        _ action: ExportAction, session: DocumentSession,
        currentSession: @escaping @MainActor @Sendable () -> DocumentSession?
    ) async -> ExportOutcome {
        await export(
            .action(action), session: session, currentSession: currentSession, uploadConsentID: nil,
            isAllowed: { .allowed })
    }

    public func saveOptimized(
        _ session: DocumentSession, using dialogs: OptimizedSaveDialogs,
        currentSession: @escaping @MainActor @Sendable () -> DocumentSession?
    ) async -> ExportOutcome {
        await export(
            .optimizedSave(dialogs), session: session, currentSession: currentSession, uploadConsentID: nil,
            isAllowed: { .allowed })
    }

    /// Builds one sanitized PNG `ShareSnapshot` for opt-in local library archiving (ADR-015), whatever
    /// format the other exports use.
    public func makeSanitizedSnapshot(
        for session: DocumentSession, options: ExportOptions
    ) async throws(ExportServiceError) -> ShareSnapshot {
        var resolved = options
        resolved.formatChoice = .fixed(.png)
        resolved.scale = Self.resolvedExportScale(
            baseScale: resolved.scale, document: session.document,
            downscalesRetina: settings.preferences.downscalesRetinaExports)
        return try await exporter.makeSnapshot(of: session, options: resolved, date: clock.now())
    }

    /// Exports `session` as `sliceCount` (`2...4`) contiguous horizontal sanitized slices saved
    /// atomically into `folder` via `FileSink` (FR-13). Refuses when busy or when the session changes
    /// before writing.
    public func exportCarouselSlices(
        of session: DocumentSession, sliceCount: Int, to folder: URL,
        currentSession: @escaping @MainActor @Sendable () -> DocumentSession?
    ) async -> ExportOutcome {
        guard !isBusy else { return .rejectedBusy }
        operation = Operation(documentID: session.document.id)
        defer { operation = nil }
        var options = exportOptions(for: .saveToFolder(folder))
        options.scale = Self.resolvedExportScale(
            baseScale: options.scale, document: session.document,
            downscalesRetina: settings.preferences.downscalesRetinaExports)
        let date = clock.now()
        let snapshots: [ShareSnapshot]
        let renderTask = Task<[ShareSnapshot], any Error> { [exporter, session, sliceCount, options, date] in
            try await exporter.makeCarouselSnapshots(
                of: session, sliceCount: sliceCount, options: options, date: date)
        }
        carouselTask = renderTask
        defer { carouselTask = nil }
        do {
            snapshots = try await renderTask.value
        } catch let error as ExportServiceError {
            return isCanceled ? .canceled : .failed(error.failure)
        } catch {
            return .canceled
        }
        guard !isCanceled else { return .canceled }
        guard let live = currentSession(), snapshots.allSatisfy({ live.accepts($0) }) else {
            return .failed(.staleDocument)
        }
        var lastSaved: URL?
        for slice in snapshots {
            guard !isCanceled else {
                return lastSaved.map { .alreadyCompleted(.saved($0)) } ?? .canceled
            }
            guard let live = currentSession(), live.accepts(slice) else {
                return lastSaved.map { .alreadyCompleted(.saved($0)) } ?? .failed(.staleDocument)
            }
            do throws(SinkError) {
                lastSaved = try await files.saveUnique(slice, in: folder)
            } catch {
                return .failed(Self.failure(for: error))
            }
        }
        return lastSaved.map { .saved($0) } ?? .failed(.renderFailed)
    }

    /// Reuses an immutable `ShareSnapshot` across steps of one automatic export batch when the
    /// session identity (documentID, revision, privacyEpoch) and resolved `ExportOptions` match.
    /// Every step still runs its own live freshness, preference, folder and consent checks.
    @MainActor
    private final class BatchSnapshotCache {
        private var entries: [(options: ExportOptions, snapshot: ShareSnapshot)] = []

        func snapshot(for session: DocumentSession, options: ExportOptions) -> ShareSnapshot? {
            entries.first(where: {
                $0.options == options && $0.snapshot.documentID == session.document.id
                    && $0.snapshot.revision == session.revision && $0.snapshot.privacyEpoch == session.privacyEpoch
            })?.snapshot
        }

        func store(_ snapshot: ShareSnapshot, for session: DocumentSession, options: ExportOptions) {
            guard snapshot.documentID == session.document.id, snapshot.revision == session.revision,
                snapshot.privacyEpoch == session.privacyEpoch
            else { return }
            entries.append((options, snapshot))
        }
    }

    /// The automatic path: `isAllowed` is the step's live check after its render, and an upload
    /// carries the consent identity its batch was planned with.
    private func export(
        _ request: Request, session: DocumentSession,
        currentSession: @escaping @MainActor @Sendable () -> DocumentSession?,
        uploadConsentID: UUID?, isAllowed: @escaping @MainActor () -> AutomaticStepCheck,
        batchCache: BatchSnapshotCache? = nil
    ) async -> ExportOutcome {
        let exporter = self.exporter
        let downscaled = downscaledExportScale(for: session)
        return await run(
            request, documentID: session.document.id, uploadConsentID: uploadConsentID, isAllowed: isAllowed,
            fixedScale: downscaled,
            cachedSnapshot: { options in batchCache?.snapshot(for: session, options: options) },
            makeSnapshot: { options, date in
                let snapshot = try await exporter.makeSnapshot(of: session, options: options, date: date)
                batchCache?.store(snapshot, for: session, options: options)
                return snapshot
            },
            isCurrent: { snapshot in currentSession()?.accepts(snapshot) == true })
    }

    /// Resolves the effective export scale for `document`, applying "Downscale Retina captures to 1×"
    /// (G-11) when enabled at 100% base scale for single-capture Retina documents. Shared by both
    /// export and Output Preview so preview matches Copy and Save identically.
    public static func resolvedExportScale(baseScale: Double, document: Document, downscalesRetina: Bool) -> Double {
        guard downscalesRetina, abs(baseScale - 1.0) < 0.0001, document.assets.count == 1,
            let pixelScale = document.assets.values.first?.pointPixelScale,
            pixelScale.isFinite, pixelScale > 1
        else { return baseScale }
        let scaled = 1.0 / pixelScale
        return min(max(scaled, ExportOptions.validScaleRange.lowerBound), ExportOptions.validScaleRange.upperBound)
    }

    private func downscaledExportScale(for session: DocumentSession) -> Double? {
        let base = settings.preferences.defaultExportScale
        let resolved = Self.resolvedExportScale(
            baseScale: base, document: session.document,
            downscalesRetina: settings.preferences.downscalesRetinaExports)
        return abs(resolved - base) > 0.0001 ? resolved : nil
    }

    /// Exports a pin's sanitized raster (FR-09, ADR-007) at its own size. `isCurrent` is false once
    /// the pin was closed or invalidated; a pending drag is revoked through `invalidatePendingDrag`.
    public func export(
        _ action: PinExportAction, pinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async -> ExportOutcome {
        let exporter = self.exporter
        return await run(
            .action(action == .copy ? .copy : .drag), documentID: exportID, uploadConsentID: nil, fixedScale: 1,
            makeSnapshot: { options, date in
                try await exporter.makeSnapshot(
                    ofPinned: image, exportID: exportID, privacyEpoch: privacyEpoch, options: options, date: date)
            },
            isCurrent: { snapshot in snapshot.documentID == exportID && isCurrent() })
    }

    private func run(
        _ request: Request, documentID: DocumentID, uploadConsentID: UUID?,
        isAllowed: @escaping @MainActor () -> AutomaticStepCheck = { .allowed }, fixedScale: Double? = nil,
        cachedSnapshot: @escaping @MainActor (ExportOptions) -> ShareSnapshot? = { _ in nil },
        makeSnapshot: @escaping @MainActor (ExportOptions, Date) async throws -> ShareSnapshot,
        isCurrent: @escaping @MainActor @Sendable (ShareSnapshot) -> Bool
    ) async -> ExportOutcome {
        let started = clock.uptime()
        let outcome = await perform(
            request, documentID: documentID, uploadConsentID: uploadConsentID, isAllowed: isAllowed,
            fixedScale: fixedScale, cachedSnapshot: cachedSnapshot, makeSnapshot: makeSnapshot, isCurrent: isCurrent)
        recordDiagnostics(outcome, of: request, duration: clock.uptime() - started)
        return outcome
    }

    /// One typed line per export outcome; a busy refusal started nothing and is not recorded.
    private func recordDiagnostics(_ outcome: ExportOutcome, of request: Request, duration: Duration) {
        guard let diagnostics else { return }
        let sink: DiagnosticExportSink =
            switch request {
            case .action(.copy): .clipboard
            case .action(.save), .action(.saveToFolder), .optimizedSave: .file
            case .action(.drag): .drag
            case .action(.upload): .github
            case .action(.print): .print
            }
        let format: DiagnosticImageFormat =
            switch options(for: request).formatChoice {
            case .fixed(.png): .png
            case .fixed(.jpeg): .jpeg
            case .fixed(.heic): .heic
            case .automatic: .automatic
            }
        switch outcome {
        case .copied, .printed, .saved, .dragged, .uploaded, .alreadyCompleted:
            diagnostics.record(.exportFinished(sink: sink, format: format, duration: duration))
        case .canceled:
            diagnostics.record(.exportCancelled(sink: sink, format: format, duration: duration))
        case .failed(let failure):
            diagnostics.record(
                .exportFailed(sink: sink, format: format, failure: DiagnosticExportFailure(failure), duration: duration)
            )
        case .rejectedBusy:
            break
        }
    }

    private func perform(
        _ request: Request, documentID: DocumentID, uploadConsentID: UUID?,
        isAllowed: @escaping @MainActor () -> AutomaticStepCheck, fixedScale: Double?,
        cachedSnapshot: @escaping @MainActor (ExportOptions) -> ShareSnapshot?,
        makeSnapshot: @escaping @MainActor (ExportOptions, Date) async throws -> ShareSnapshot,
        isCurrent: @escaping @MainActor @Sendable (ShareSnapshot) -> Bool
    ) async -> ExportOutcome {
        guard !isBusy else { return .rejectedBusy }
        let operation = Operation(documentID: documentID)
        self.operation = operation
        state = .requested
        let consentID = uploadConsentID ?? settings.githubUploadConsentID
        defer {
            self.operation = nil
            snapshotTask = nil
            uploadTask = nil
        }

        apply(.snapshot)
        apply(.sanitize)
        apply(.render)

        // The export pipeline is the one admission point for these options.
        var options = options(for: request)
        if let fixedScale { options.scale = fixedScale }
        let snapshot: ShareSnapshot
        switch await acquireSnapshot(
            options: options, isAllowed: isAllowed, cachedSnapshot: cachedSnapshot, makeSnapshot: makeSnapshot)
        {
        case .success(let value): snapshot = value
        case .failure(let earlyOutcome): return earlyOutcome
        }
        apply(.encode)

        guard isCurrent(snapshot) else { return fail(.staleDocument) }
        // The setting that authorized an automatic write may have changed during the render.
        switch isAllowed() {
        case .allowed: break
        case .revoked:
            apply(.cancel)
            return .canceled
        case .failed(let failure): return fail(failure)
        }

        return await deliverAction(
            request, snapshot: snapshot, operationID: operation.id, consentID: consentID, isCurrent: isCurrent)
    }

    private enum SnapshotAcquisition {
        case success(ShareSnapshot)
        case failure(ExportOutcome)
    }

    private func acquireSnapshot(
        options: ExportOptions, isAllowed: @MainActor () -> AutomaticStepCheck,
        cachedSnapshot: @MainActor (ExportOptions) -> ShareSnapshot?,
        makeSnapshot: @escaping @MainActor (ExportOptions, Date) async throws -> ShareSnapshot
    ) async -> SnapshotAcquisition {
        if let reused = cachedSnapshot(options) {
            return isCanceled ? .failure(cancelBeforeCommit()) : .success(reused)
        }
        let date = clock.now()
        let task = Task<ShareSnapshot, any Error> { try await makeSnapshot(options, date) }
        snapshotTask = task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        if isCanceled { return .failure(cancelBeforeCommit()) }
        switch result {
        case .success(let value): return .success(value)
        // Nobody needs to hear that a step failed which its setting no longer asks for.
        case .failure where isAllowed() == .revoked: return .failure(cancelBeforeCommit())
        case .failure(let error): return .failure(fail((error as? ExportServiceError)?.failure ?? .renderFailed))
        }
    }

    private func deliverAction(
        _ request: Request, snapshot: ShareSnapshot, operationID: UUID, consentID: UUID,
        isCurrent: @escaping @MainActor @Sendable (ShareSnapshot) -> Bool
    ) async -> ExportOutcome {
        do throws(SinkError) {
            switch request {
            case .action(.copy):
                apply(.commit)
                try clipboard.write(snapshot)
                return complete(.copied)
            case .action(.print):
                apply(.commit)
                try printer.present(snapshot)
                return complete(.printed)
            case .action(.save(let url, let format, let replacing)):
                return try await deliverSave(snapshot, to: url, format: format, replacing: replacing)
            case .action(.saveToFolder(let folder)):
                apply(.commit)
                return complete(.saved(try await files.saveUnique(snapshot, in: folder)))
            case .action(.upload(let destination, let intent)):
                return await deliverUpload(
                    snapshot, to: destination, intent: intent, operationID: operationID,
                    consentID: consentID, isCurrent: isCurrent)
            case .action(.drag):
                return try await deliverDrag(snapshot)
            case .optimizedSave(let dialogs):
                return await deliverOptimizedSave(snapshot, using: dialogs, isCurrent: isCurrent)
            }
        } catch {
            return fail(Self.failure(for: error))
        }
    }

    private func deliverSave(
        _ snapshot: ShareSnapshot, to url: URL, format: ExportFormatChoice, replacing: URL?
    ) async throws(SinkError) -> ExportOutcome {
        apply(.commit)
        let destination = format == .automatic ? Self.named(url, for: snapshot.format) : url
        // Consent travels with this save and names one file. A retry that renders again
        // may resolve to another (Automatic), which is then created exclusively and, if
        // it exists, reported so the person is asked about it by name (FR-07).
        let replaces = replacing?.standardizedFileURL == destination.standardizedFileURL
        do throws(SinkError) {
            return complete(.saved(try await files.save(snapshot, to: destination, overwrite: replaces)))
        } catch .destinationExists {
            return fail(.destinationExists(destination))
        }
    }

    private func deliverUpload(
        _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
        operationID: UUID, consentID: UUID,
        isCurrent: @escaping @MainActor @Sendable (ShareSnapshot) -> Bool
    ) async -> ExportOutcome {
        guard let upload else { return fail(.upload(.missingCredential)) }
        // No request of any kind (lookups included) for consent that is no longer live.
        guard settings.githubUploadConsentID == consentID, !isCanceled else { return cancelBeforeCommit() }
        let settings = self.settings
        let consentHolds = { @MainActor @Sendable () -> Bool in
            settings.githubUploadConsentID == consentID
                && settings.preferences.githubUpload?.automatic == true
                && settings.preferences.githubUpload?.destination == destination
        }
        let isLive = { @MainActor @Sendable [weak self] () -> Bool in
            guard let self, self.operation?.id == operationID, !self.isCanceled else { return false }
            return self.uploadTask?.isCancelled != true && consentHolds() && isCurrent(snapshot)
        }
        let task = Task<URL, any Error> { [weak self] in
            guard !Task.isCancelled else { throw GitHubUploadFailure.canceled }
            return try await upload.upload(
                snapshot, to: destination, intent: intent, isLive: isLive,
                isCurrent: { [weak self] in
                    guard !Task.isCancelled, let self, isLive() else { return false }
                    self.apply(.commit)
                    return true
                })
        }
        uploadTask = task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
            Task { @MainActor [weak self] in
                guard let self, self.operation?.id == operationID else { return }
                self.cancelOperation()
            }
        }
        switch result {
        case .success(let url): return complete(.uploaded(url))
        case .failure(let error):
            let failure = (error as? GitHubUploadFailure) ?? .completionUnknown
            let canceledBeforeCommit = (!consentHolds() || isCanceled) && state != .committing
            return failure == .canceled || canceledBeforeCommit ? cancelBeforeCommit() : fail(.upload(failure))
        }
    }

    private func deliverDrag(_ snapshot: ShareSnapshot) async throws(SinkError) -> ExportOutcome {
        let lease = ExportLease()
        dragOffer = DragOffer(documentID: snapshot.documentID, lease: lease)
        defer {
            lease.revoke()
            dragOffer = nil
        }
        let delivery: Result<DragDeliveryOutcome, SinkError>
        do throws(SinkError) {
            delivery = .success(try await drag.deliver(snapshot, lease: lease))
        } catch {
            delivery = .failure(error)
        }
        // Not the lease: the sink revokes that however its offer ends.
        let wasWithdrawn = dragOffer?.isOpen == false
        // The offer is over, but a receiver may still be writing the file, also after the write of
        // another one failed: report what it did.
        if await lease.revokeAndWait() {
            // What the failed write left behind still needs the person.
            if case .failure(.leftover(let name)) = delivery { drag.reportLeftover(name) }
            apply(.commit)
            return complete(.dragged)
        }
        let ending = try delivery.get()
        if operation?.isCanceled != true, wasWithdrawn || ending == .delivered { return fail(.staleDocument) }
        apply(.cancel)
        return .canceled
    }

    private func deliverOptimizedSave(
        _ snapshot: ShareSnapshot, using dialogs: OptimizedSaveDialogs,
        isCurrent: @MainActor (ShareSnapshot) -> Bool
    ) async -> ExportOutcome {
        func canDeliver() -> Bool { !isCanceled && isCurrent(snapshot) }

        let details = OptimizedSaveDetails(
            format: snapshot.format, pixelSize: snapshot.pixelSize, byteCount: snapshot.bytes.count,
            suggestedFilename: snapshot.suggestedFilename,
            preferredFolder: settings.preferences.preferredSaveFolderBookmark.flatMap(folders.resolveFolder))
        guard canDeliver(), let selected = await waitForDialog({ await dialogs.chooseDestination(details) }),
            canDeliver()
        else { return cancelPreparedSave() }
        guard selected.isFileURL, !selected.hasDirectoryPath else { return fail(.system(code: Int(EINVAL))) }
        let destination = Self.named(selected, for: snapshot.format).standardizedFileURL

        var overwrite = false
        while canDeliver() {
            apply(.commit)
            do throws(SinkError) {
                let saved = try await files.save(snapshot, to: destination, overwrite: overwrite)
                return complete(.saved(saved), callerCanceled: Task.isCancelled)
            } catch .destinationExists {
                guard !overwrite else { return fail(.destinationExists(destination)) }
                apply(.destinationCollision)
                guard canDeliver(), await waitForDialog({ await dialogs.confirmReplacement(destination) }) == true
                else { break }
                overwrite = true
            } catch {
                return fail(Self.failure(for: error))
            }
        }
        return cancelPreparedSave()
    }

    private func waitForDialog<Value: Sendable>(_ show: @escaping @MainActor () async -> Value?) async -> Value? {
        let task = Task<Value?, Never> {
            guard !Task.isCancelled else { return nil }
            return await show()
        }
        dismissDialog = { task.cancel() }
        defer { dismissDialog = nil }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func cancelBeforeCommit() -> ExportOutcome {
        if state != .canceled { apply(.cancel) }
        return .canceled
    }

    private func cancelPreparedSave() -> ExportOutcome {
        if state == .encoding { apply(.cancel) }
        return .canceled
    }

    private func complete(_ completed: ExportOutcome, callerCanceled: Bool = false) -> ExportOutcome {
        if operation?.isCanceled == true || callerCanceled {
            apply(.cancel)
            return .alreadyCompleted(completed)
        }
        apply(.committed)
        return completed
    }

    /// Cancels the running export. Before the commit nothing is written; during the commit the
    /// write completes and the outcome says so.
    public func cancel() {
        batch?.isCanceled = true
        cancelOperation()
    }

    /// Closing one editor cancels only the snapshot, upload and batch owned by its document.
    public func cancel(documentID: DocumentID) {
        if batch?.documentID == documentID { batch?.isCanceled = true }
        if isBusy(documentID: documentID) { cancelOperation() }
    }

    private func cancelOperation() {
        guard isBusy else { return }
        operation?.isCanceled = true
        dismissDialog?()
        uploadTask?.cancel()
        carouselTask?.cancel()
        guard dragOffer == nil else { return withdrawDragOffer() }
        switch state {
        case .requested, .snapshotting, .sanitizing, .rendering, .encoding:
            snapshotTask?.cancel()
            apply(.cancel)
        default:
            break
        }
    }

    /// The document changed or its editor closed: revokes its pending drag, which blocks a write
    /// not yet claimed. A receiver that already claimed the lease can finish.
    func invalidatePendingDrag(documentID: DocumentID) {
        if dragOffer?.documentID == documentID { withdrawDragOffer() }
    }

    private func withdrawDragOffer() {
        guard let offer = dragOffer, offer.isOpen else { return }
        // The sink revokes the lease of an offer that ended: whatever comes after that ended nothing.
        if offer.lease.revoke() { dragOffer?.isOpen = false }
        drag.dismiss()
    }

    /// Permission to write the Library copy of `documentID`. Pass it to `endLibraryCopy` afterwards.
    public func beginLibraryCopy(of documentID: DocumentID) -> ExportLease {
        let lease = ExportLease()
        libraryCopies[documentID]?.revoke()
        libraryCopies[documentID] = lease
        return lease
    }

    public func endLibraryCopy(_ lease: ExportLease) {
        for (documentID, copy) in libraryCopies where copy === lease {
            libraryCopies[documentID] = nil
            heldForLibraryCopy.removeValue(forKey: documentID)?.forEach { $0() }
        }
    }

    /// Runs `release` as soon as no Library copy of `documentID` can still read its pixels.
    func afterLibraryCopy(of documentID: DocumentID, _ release: @escaping () -> Void) {
        guard libraryCopies[documentID] != nil else { return release() }
        heldForLibraryCopy[documentID, default: []].append(release)
    }

    /// A fresh document made from `source`'s pixels withdraws the same copy.
    func shareLibraryCopy(of source: DocumentID, with documentID: DocumentID) {
        libraryCopies[documentID] = libraryCopies[source]
    }

    /// The document changed or its editor closed: its older pixels must not reach the Library.
    func revokeLibraryCopy(of documentID: DocumentID) {
        libraryCopies[documentID]?.revoke()
    }

    /// The Library was turned off or moved, the screen locked, or the Mac is going to sleep.
    public func revokeLibraryCopies() {
        libraryCopies.values.forEach { $0.revoke() }
    }

    /// The automatic batch the settings choose right now. Call it synchronously when the capture
    /// completes, before anything else can run on the main actor, and pass it to
    /// `runAutomaticExports`.
    public func automaticExportPlan() -> AutomaticExportPlan {
        let chosen = settings.preferences
        let save: AutomaticExportPlan.Save? =
            chosen.autoSave
            ? chosen.preferredSaveFolderBookmark.flatMap(folders.resolveFolder).map { .folder($0) }
                ?? .folderUnavailable : nil
        return AutomaticExportPlan(
            copy: chosen.autoCopy, save: save, saveFolderSelection: settings.saveFolderSelection,
            upload: chosen.githubUpload.flatMap { $0.automatic ? $0.destination : nil },
            uploadConsentID: settings.githubUploadConsentID)
    }

    /// Automatic copy/save/upload after a capture, only the steps `plan` chose (off by default).
    public func runAutomaticExports(
        _ plan: AutomaticExportPlan, for session: DocumentSession,
        currentSession: @escaping @MainActor @Sendable () -> DocumentSession?
    ) async -> [ExportOutcome] {
        guard !Task.isCancelled else { return [.canceled] }
        guard batch == nil, !isBusy else { return [.failed(.busy)] }
        batch = Batch(documentID: session.document.id)
        defer { batch = nil }
        let settings = self.settings
        // `plan` holds the steps and the save folder chosen when the capture was taken. A step runs
        // only if it is still allowed when it starts, and the same live check runs again after its
        // render.
        var outcomes: [ExportOutcome] = []
        let batchCache = BatchSnapshotCache()
        let copyCheck = { @MainActor () -> AutomaticStepCheck in settings.preferences.autoCopy ? .allowed : .revoked }
        if plan.copy, copyCheck() == .allowed {
            outcomes.append(
                await export(
                    .action(.copy), session: session, currentSession: currentSession, uploadConsentID: nil,
                    isAllowed: copyCheck, batchCache: batchCache))
        }
        guard batch?.isCanceled == false, !Task.isCancelled else { return outcomes }
        if let save = plan.save {
            let saveCheck = { @MainActor [folders] () -> AutomaticStepCheck in
                // Off, or another folder chosen since the capture: skipped without a message.
                guard settings.preferences.autoSave, settings.saveFolderSelection == plan.saveFolderSelection
                else { return .revoked }
                // The planned folder (its bookmark may have been renewed after a move) that does
                // not resolve, such as an ejected volume, is a failure.
                guard case .folder(let folder) = save,
                    let live = settings.preferences.preferredSaveFolderBookmark.flatMap(folders.resolveFolder)
                else { return .failed(.accessDenied) }
                return live == folder ? .allowed : .revoked
            }
            switch saveCheck() {
            case .allowed:
                if case .folder(let folder) = save {
                    outcomes.append(
                        await export(
                            .action(.saveToFolder(folder)), session: session, currentSession: currentSession,
                            uploadConsentID: nil, isAllowed: saveCheck, batchCache: batchCache))
                }
            case .revoked: break
            case .failed(let failure): outcomes.append(.failed(failure))
            }
        }
        guard batch?.isCanceled == false, !Task.isCancelled else { return outcomes }
        if let destination = plan.upload, let live = settings.preferences.githubUpload, live.automatic,
            live.destination == destination, settings.githubUploadConsentID == plan.uploadConsentID
        {
            outcomes.append(
                await export(
                    .action(.upload(to: destination, intent: UUID())), session: session,
                    currentSession: currentSession, uploadConsentID: plan.uploadConsentID, isAllowed: { .allowed },
                    batchCache: batchCache))
        }
        return outcomes
    }

    private func options(for request: Request) -> ExportOptions {
        switch request {
        case .action(let action): return exportOptions(for: action)
        case .optimizedSave:
            var options = settings.exportOptions
            options.formatChoice = .automatic
            return options
        }
    }

    public func exportOptions(for action: ExportAction) -> ExportOptions {
        var options = settings.exportOptions
        switch action {
        case .copy, .print: options.formatChoice = .fixed(.png)
        case .save(_, let format, _): options.formatChoice = format
        case .saveToFolder, .drag, .upload: break
        }
        return options
    }

    /// `url` with an extension for `format`: kept when it already names it (.jpg or .jpeg for
    /// JPEG), replaced when it names another known image extension, and appended otherwise so
    /// non-image dot suffixes (such as `report.v2`) are preserved.
    static func named(_ url: URL, for format: ExportFormat) -> URL {
        let current = url.pathExtension.lowercased()
        let matches =
            switch format {
            case .png: current == "png"
            case .jpeg: current == "jpg" || current == "jpeg"
            case .heic: current == "heic"
            }
        if matches { return url }
        let knownImageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]
        let base = knownImageExtensions.contains(current) ? url.deletingPathExtension() : url
        return base.appendingPathExtension(format.fileExtension)
    }

    // MARK: Helpers

    private func fail(_ failure: ExportFailure) -> ExportOutcome {
        if state == .canceled { return .canceled }
        apply(.fail(failure))
        return .failed(failure)
    }

    private func apply(_ event: ExportEvent) {
        do {
            state = try state?.next(event)
        } catch {
            assertionFailure("\(error)")
        }
    }

    /// What to tell the person about a Library copy that `error` ended; nil when its permission was
    /// withdrawn, which is no failure.
    public static func libraryCopyFailure(_ error: any Error) -> ExportFailure? {
        switch error {
        case let error as ExportServiceError: error.failure
        case LibraryStoreError.canceled: nil
        case LibraryStoreError.writeFailed(let error): failure(for: error)
        default: .accessDenied
        }
    }

    static func failure(for error: SinkError) -> ExportFailure {
        switch error {
        case .clipboardWriteFailed: .clipboardFailed
        case .printFailed: .printFailed
        case .destinationExists: .destinationExists(nil)
        case .nameTooLong: .nameTooLong
        case .accessDenied: .accessDenied
        case .diskFull: .diskFull
        case .volumeUnavailable: .volumeUnavailable
        case .writeFailed(let code): .system(code: code)
        case .leftover(let name): .leftover(name: name)
        }
    }
}
