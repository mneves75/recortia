import Domain
import Foundation

public enum EditorExportRequest: Hashable, Sendable {
    case copy
    /// A destination the user chose in a save panel, in the format that panel named;
    /// `replacing` is the existing file the person agreed to replace, as its collision named it.
    case save(URL, format: ExportFormatChoice, replacing: URL?)
    case saveToPreferredFolder
    case drag
    /// File › Print… (B-9a): the sanitized PNG, admitted like Copy.
    case print
}

// Export (FR-07) and pinning (FR-09). Every external write goes through `ExportCoordinator`
// (sanitized ShareSnapshot) or `PinsModel` (sanitized render); nothing here encodes or writes.
extension EditorModel {
    /// Shows an automatic export's outcome in the notice slot and returns true, or returns false
    /// when the editor is closed or a failure meets the masking count and its review reminder,
    /// which an export report never replaces (T1 security 3C); the caller raises that failure as
    /// an alert. A success waits instead and takes the slot once the count is dismissed.
    @discardableResult
    public func reportAutomaticExport(_ outcome: ExportOutcome) -> Bool {
        guard !isClosed else { return false }
        if case .sensitiveTextMasked = notice {
            if case .failed = outcome { return false }
            waitingNotices.append(.exported(outcome))
            return true
        }
        if case .failed(let failure) = outcome {
            post(.automaticExportFailed(failure))
        } else {
            post(.exported(outcome))
        }
        return true
    }

    /// Runs the automatic batch planned when this editor's capture completed (R-3) on the capture
    /// as it opened or, with automatic masking, as the masks left it. That state is frozen when
    /// masking settles; any later change, the person's Undo included, makes the batch stale rather
    /// than exporting it. Masking that failed skips the batch, and closing the editor cancels it.
    /// Masking defers the batch, so it waits for another editor's export to free the shared slot
    /// instead of failing busy (T1 review R-2).
    public func runAutomaticExports(_ plan: AutomaticExportPlan) async -> [ExportOutcome] {
        guard !isClosed, !Task.isCancelled else { return [.canceled] }
        let baseline = await autoRedactionSettled()
        guard !isClosed, !Task.isCancelled else { return [.canceled] }
        guard let baseline else { return [.failed(.maskingUnfinished)] }
        if environment.export.isBusy {
            guard await waitForExportSlot() else { return [.canceled] }
            // An edit while it waited makes the frozen capture stale: nothing is rendered.
            guard session.accepts(baseline.requestIdentity()) else { return [.failed(.staleDocument)] }
        }
        guard !isClosed, !Task.isCancelled else { return [.canceled] }
        return await environment.export.runAutomaticExports(
            plan, for: baseline,
            currentSession: { [weak self] in
                guard let self, !self.isClosed, !Task.isCancelled, !self.isDrawingCover else { return nil }
                return self.session
            })
    }

    /// Why the image may not leave the editor now, told to the person; nil when it may.
    private func outputRefusal() -> ExportFailure? {
        guard admitsAction(explaining: true) else { return .maskingUnfinished }
        // The canvas already shows the cover, but the document gets it when the pointer is released.
        guard !isDrawingCover else {
            post(.coverUnfinished)
            return .maskingUnfinished
        }
        guard isPreviewReady else {
            post(.previewFailed)
            return .renderFailed
        }
        return nil
    }

    /// The session for the check after a render, before anything is written (R2-D12b): nil when the
    /// image may no longer leave the editor.
    private var outputSession: DocumentSession? {
        isClosed || !isPreviewReady || isDrawingCover ? nil : session
    }

    @discardableResult
    public func export(_ request: EditorExportRequest) async -> ExportOutcome {
        guard !isClosed else { return .failed(.staleDocument) }
        if let refusal = outputRefusal() { return .failed(refusal) }
        let action: ExportAction
        switch request {
        case .copy:
            action = .copy
        case .save(let url, let format, let replacing):
            action = .save(to: url, format: format, replacing: replacing)
        case .drag:
            action = .drag
        case .print:
            action = .print
        case .saveToPreferredFolder:
            guard let bookmark = environment.settings.preferences.preferredSaveFolderBookmark,
                let folder = environment.folders.resolveFolder(bookmark: bookmark)
            else {
                post(.noPreferredFolder)
                return .failed(.accessDenied)
            }
            action = .saveToFolder(folder)
        }
        let (revision, begun) = (session.revision, noticeSerial)
        let outcome = await environment.export.export(
            action, session: session, currentSession: { [weak self] in self?.outputSession })
        guard !isClosed else { return outcome }
        if outcome == .failed(.staleDocument), !isPreviewReady {
            post(.previewFailed, begun: begun)
            return .failed(.renderFailed)
        }
        // The exported state is now outside the app: closing no longer needs to ask.
        if outcome.didWrite, session.revision == revision { session.markSaved() }
        if outcome != .canceled { post(.exported(outcome), begun: begun) }
        return outcome
    }

    /// Suspends until no export runs; false when the editor closed or the task was cancelled first.
    /// The coordinator sets and clears its operation without suspending between a batch's steps,
    /// so a free slot observed on the main actor is still free when the batch starts.
    private func waitForExportSlot() async -> Bool {
        let export = environment.export
        while export.isBusy, !isClosed, !Task.isCancelled {
            await exportSlotWaiters.wait(cancelledValue: ()) {
                withObservationTracking {
                    _ = export.isBusy
                } onChange: { [weak self] in
                    Task { @MainActor in self?.resumeExportSlotWaiters() }
                }
            }
        }
        return !isClosed && !Task.isCancelled
    }

    func resumeExportSlotWaiters() {
        exportSlotWaiters.resumeAll(returning: ())
    }

    /// This editor's own export: drives its progress and Cancel Export.
    public var isExporting: Bool { environment.export.isBusy(documentID: session.document.id) }

    /// Whether the shared export slot is free. Copy, Save and Drag Out need it, so they are
    /// unavailable while any editor exports instead of opening a panel that would be refused.
    public var canStartExport: Bool { !isClosed && admitsAction() && !environment.export.isBusy }

    public func cancelExport() { environment.export.cancel(documentID: session.document.id) }

    /// Exports the sanitized document split into `count` (`2...4`) numbered horizontal carousel
    /// slices into `folder` (FR-13). Refuses while masking is pending or preview is not ready.
    @discardableResult
    public func exportCarouselSlices(count: Int, to folder: URL) async -> ExportOutcome {
        guard !isClosed else { return .canceled }
        if let refusal = outputRefusal() { return .failed(refusal) }
        let (revision, begun) = (session.revision, noticeSerial)
        let outcome = await environment.export.exportCarouselSlices(
            of: session, sliceCount: count, to: folder, currentSession: { [weak self] in self?.outputSession })
        if case .saved = outcome, session.revision == revision { session.markSaved() }
        if outcome != .canceled { post(.exported(outcome), begun: begun) }
        return outcome
    }

    /// Pins a sanitized render of the current document.
    /// Whether Pin is offered. It does not share the export slot, so an export in progress does not matter.
    public var canPin: Bool { !isClosed && admitsAction() }

    public func pin() async {
        guard !isClosed, outputRefusal() == nil else { return }
        let begun = noticeSerial
        do {
            try await environment.pins.pin(session, currentSession: { [weak self] in self?.outputSession })
            post(.pinned, begun: begun)
        } catch {
            post(error == .staleDocument && !isPreviewReady ? .previewFailed : .pinFailed(error), begun: begun)
        }
    }

    /// Ends the editor: cancels in-flight work, drops late results, and releases the pixels of
    /// every asset this editor held (undo history included). Idempotent.
    public func close() {
        _ = finishClose(keepsDocument: false)
    }

    /// Closes like `close()` but returns the document without its history, and leaves the pixels of
    /// its assets to the caller (`ClosedCaptureSlot`). When masking forbids keeping it
    /// (`isKeptOnClose`, read before closing settles the masking), it closes like `close()` and
    /// returns nil.
    func closeKeepingDocument() -> DocumentSession? {
        finishClose(keepsDocument: isKeptOnClose)
    }

    private func finishClose(keepsDocument: Bool) -> DocumentSession? {
        guard !isClosed else { return nil }
        cancelGesture()
        endContinuousChange()
        textEditing = nil
        isClosed = true
        cancelAutoRedaction()
        closeTextRedaction()
        resumeExportSlotWaiters()
        waitingNotices = []
        environment.export.cancel(documentID: session.document.id)
        environment.export.revokeLibraryCopy(of: session.document.id)
        invalidateColorPick()
        highlightSnapTask?.cancel()
        highlightSnapTask = nil
        clearContrastColors()
        clearRuler()
        snapGuides = []
        baseTask?.cancel()
        outputTask?.cancel()
        baseTask = nil
        outputTask = nil
        clearRecognition()
        clearQR()
        baseImage = nil
        outputPreview = nil
        clearTransientCaches()
        let kept = keepsDocument ? session.withoutHistory() : nil
        session = session.withoutHistory()
        let held = kept.map { Set($0.document.assets.keys) } ?? []
        for id in knownAssets where !held.contains(id) { environment.assets.release(id) }
        knownAssets = []
        return kept
    }
}
