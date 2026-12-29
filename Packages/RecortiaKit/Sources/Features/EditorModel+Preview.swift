import CoreGraphics
import Domain
import Foundation

/// The document fields `renderBase` reads, plus the privacy epoch. Annotations, callouts, crop,
/// resize, and presentation are drawn live by the canvas and never re-render the base.
struct BaseKey: Equatable {
    let documentID: DocumentID
    let privacyEpoch: UInt64
    let assets: [AssetID: ImageAssetInfo]
    let canvasSize: Size<DocumentSpace>
    let layers: [ImageLayer]
    let masks: [SecureMask]
    let obfuscations: [CosmeticObfuscation]
}

/// The whole document plus the privacy epoch and resolved output scale, for the full output preview.
struct OutputKey: Equatable {
    let document: Document
    let privacyEpoch: UInt64
    let scale: Double
}

// Sanitized preview pipeline (FR-04, RED-03). At most one render of each kind runs at a time; a
// change during a render queues exactly one follow-up for the latest state.
//
// Acceptance: a finished render is installed when `DocumentSession.accepts` its identity, or when
// every field it read is unchanged (same document, privacy epoch, layers, masks, and effects), so
// annotation edits during a render do not starve the preview. A privacy-epoch change always
// rejects it: a base rendered before a mask change can never be shown (RED-03).
extension EditorModel {
    var currentBaseKey: BaseKey {
        let d = session.document
        return BaseKey(
            documentID: d.id, privacyEpoch: session.privacyEpoch, assets: d.assets, canvasSize: d.canvasSize,
            layers: d.layers, masks: d.masks, obfuscations: d.obfuscations)
    }

    var currentOutputKey: OutputKey {
        let prefs = environment.settings.preferences
        let scale = ExportCoordinator.resolvedExportScale(
            baseScale: prefs.defaultExportScale, document: session.document,
            downscalesRetina: prefs.downscalesRetinaExports)
        return OutputKey(document: session.document, privacyEpoch: session.privacyEpoch, scale: scale)
    }

    /// What the native canvas draws. The export scale is no part of it: changing that setting does not
    /// mend a canvas that could not draw.
    var currentCanvasKey: OutputKey {
        OutputKey(document: session.document, privacyEpoch: session.privacyEpoch, scale: 1)
    }

    /// True when the installed base shows exactly the current layers, masks, and effects. Pixel
    /// tools sample only a current base.
    public var isBaseCurrent: Bool { baseImage != nil && installedBaseKey == currentBaseKey }

    /// The base for magnifier previews: only one rendered for the current privacy epoch.
    public var calloutBaseImage: CGImage? {
        guard let key = installedBaseKey, key.documentID == session.document.id,
            key.privacyEpoch == session.privacyEpoch
        else { return nil }
        return baseImage
    }

    /// False while the render of what the canvas displays failed for the current state: the canvas
    /// then shows older or no pixels instead of what an export would produce, so exports and pins
    /// are refused (R2-D12). The editing view also needs its native draw of the current state not
    /// to have failed (NEW-01). A render still on its way counts as ready, as it always has. Undo
    /// back to the installed render is ready again, and so is switching Output Preview off over a
    /// base that rendered: each shows a successful render of what it displays.
    ///
    /// Readiness is a consistency rule, not a leak barrier: export bytes always come from the
    /// sanitized document, so a save that passed the recheck before a failure writes correct bytes.
    public var isPreviewReady: Bool {
        if showsOutputPreview { return failedOutputKey != currentOutputKey }
        return failedBaseKey != currentBaseKey && failedCanvasDraw != currentCanvasKey
    }

    public var isOutputPreviewCurrent: Bool { outputPreview != nil && installedOutputKey == currentOutputKey }

    func scheduleBaseRender() {
        // No render of the capture exists before its automatic masks land.
        guard !isClosed, admitsAction(), baseTask == nil else { return }
        let key = currentBaseKey
        guard key != installedBaseKey, key != failedBaseKey else { return }
        let identity = session.requestIdentity()
        let document = session.document
        let renderer = environment.renderer
        baseTask = Task { [weak self, begun = noticeSerial] in
            let result: Result<CGImage, any Error>
            do {
                result = .success(try await renderer.renderBase(document, scale: 1))
            } catch {
                result = .failure(error)
            }
            self?.finishBaseRender(result, identity: identity, key: key, begun: begun)
        }
    }

    private func finishBaseRender(
        _ result: Result<CGImage, any Error>, identity: RequestIdentity, key: BaseKey, begun: Int
    ) {
        baseTask = nil
        guard !isClosed else { return }
        if session.accepts(identity) || key == currentBaseKey {
            switch result {
            case .success(let image):
                baseImage = image
                installedBaseKey = key
                failedBaseKey = nil
            case .failure:
                // Only a failure of the visible render touches an offered drag (NEW-02).
                if !showsOutputPreview { invalidateOfferedDrag() }
                failedBaseKey = key
                post(.previewFailed, begun: begun)
            }
        } else {
            droppedResultCount += 1
        }
        scheduleBaseRender()
    }

    /// Shows the full sanitized output (crop, presentation, callouts) instead of the editing surface.
    public func setShowsOutputPreview(_ shows: Bool) {
        if shows, !admitsAction(explaining: true) { return }
        // The preview is read-only (F-04): a drag in progress and text input are abandoned, and
        // the selection, which it would not show, is cleared.
        if shows {
            cancelGesture()
            cancelTextEditing()
            clearSelection()
        }
        showsOutputPreview = shows
        if shows {
            scheduleOutputRender()
        } else {
            outputTask?.cancel()
            outputPreview = nil
            installedOutputKey = nil
            failedOutputKey = nil
            // The editing view is back: retry its failed base once, without a document edit (NEW-03).
            if failedBaseKey == currentBaseKey {
                failedBaseKey = nil
                scheduleBaseRender()
            }
        }
    }

    /// Renders the output again when it no longer is what an export would write: after an edit, and
    /// after an export setting changed.
    public func scheduleOutputRender() {
        guard !isClosed, admitsAction(), showsOutputPreview, outputTask == nil else { return }
        let key = currentOutputKey
        guard key != installedOutputKey, key != failedOutputKey else { return }
        let identity = session.requestIdentity()
        let renderer = environment.renderer
        outputTask = Task { [weak self, begun = noticeSerial] in
            let result: Result<CGImage, any Error>
            do {
                result = .success(try await renderer.render(key.document, scale: key.scale))
            } catch {
                result = .failure(error)
            }
            self?.finishOutputRender(result, identity: identity, key: key, begun: begun)
        }
    }

    private func finishOutputRender(
        _ result: Result<CGImage, any Error>, identity: RequestIdentity, key: OutputKey, begun: Int
    ) {
        outputTask = nil
        guard !isClosed, showsOutputPreview else { return }
        guard !Task.isCancelled else {
            scheduleOutputRender()
            return
        }
        if session.accepts(identity) || key == currentOutputKey {
            switch result {
            case .success(let image):
                outputPreview = image
                installedOutputKey = key
                failedOutputKey = nil
            case .failure:
                invalidateOfferedDrag()
                failedOutputKey = key
                post(.previewFailed, begun: begun)
            }
        } else {
            droppedResultCount += 1
        }
        scheduleOutputRender()
    }

    /// The visible render of the current state failed: an offered drag of it must not write either
    /// (R2-D12a). Revoked before the failure is published; a receiver that already claimed the
    /// lease may finish, as with any revocation.
    private func invalidateOfferedDrag() {
        environment.export.invalidatePendingDrag(documentID: session.document.id)
    }

    /// Called whenever the privacy epoch changed: every derivative of the old epoch is stale.
    func privacyEpochChanged() {
        let pins = environment.pins
        let before = pins.pins.count
        pins.invalidate(documentID: session.document.id, epoch: session.privacyEpoch)
        let removed = before - pins.pins.count
        inspection = nil
        pickedColor = nil
        clearContrastColors()
        // Output masks alone cannot hide every duplicate of a source-bound mask in an old base.
        baseImage = nil
        installedBaseKey = nil
        failedBaseKey = nil
        if outputPreview != nil, installedOutputKey != currentOutputKey { outputPreview = nil }
        let cleared = invalidateCompletedRecognition()
        if removed > 0 {
            post(.pinsInvalidated(removed))
        } else if cleared {
            post(.recognitionInvalidated)
        }
    }

    /// Waits until no preview render is in flight (tests and the offscreen preview harness).
    func settlePreviews() async {
        while baseTask != nil || outputTask != nil {
            if let baseTask { await baseTask.value }
            if let outputTask { await outputTask.value }
        }
    }
}
