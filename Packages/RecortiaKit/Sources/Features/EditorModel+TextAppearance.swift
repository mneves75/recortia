import Domain
import Imaging

extension EditorModel {
    /// The native canvas could not draw the current document and cleared its pixels (NEW-01). The
    /// editor is not ready, and an offered drag of it is revoked, until the canvas draws again.
    /// Repeated reports for the same state change nothing, so a redraw cannot loop.
    public func reportCanvasRenderFailure() {
        guard !isClosed else { return }
        let key = currentOutputKey
        if failedCanvasDraw != key {
            environment.export.invalidatePendingDrag(documentID: session.document.id)
            failedCanvasDraw = key
        }
        if notice != .previewFailed { post(.previewFailed) }
    }

    /// The native canvas drew the current document.
    public func reportCanvasDrawSucceeded() {
        if failedCanvasDraw != nil { failedCanvasDraw = nil }
    }

    public var canSetTextAppearance: Bool { !isClosed && admitsAction() && textEditing == nil }

    /// Nil restores automatic white; explicit transparent colors remain explicit.
    @discardableResult
    public func setTextBackgroundColor(_ color: RGBA?) -> Bool {
        guard canSetTextAppearance else { return false }
        var changes: [AnnotationID: Annotation.Style] = [:]
        do {
            for annotation in document.annotations where selection.contains(.annotation(annotation.id)) {
                guard case .text(let text) = annotation.kind, text.resolvedAppearance.isBoxed else { continue }
                var proposed = annotation.style
                proposed.fill = color
                _ = try TextLayout.metrics(for: text, style: proposed)
                changes[annotation.id] = proposed
            }
        } catch {
            reportCanvasRenderFailure()
            return false
        }
        if color == nil { endContinuousChange() }
        if !changes.isEmpty {
            guard
                edit(
                    "Text Background",
                    { document in
                        for index in document.annotations.indices {
                            if let proposed = changes[document.annotations[index].id] {
                                document.annotations[index].style = proposed
                            }
                        }
                    })
            else { return false }
        }
        style.textBackgroundColor = color
        return true
    }

    /// Admission precedes mutations and closing the previous adjustment's undo group.
    @discardableResult
    public func setTextAppearance(_ appearance: TextAppearance) -> Bool {
        guard canSetTextAppearance else { return false }
        var changes: [AnnotationID: Annotation.TextContent] = [:]
        do {
            _ = try TextLayout.nativeFont(for: appearance, size: style.fontSize)
            for annotation in document.annotations where selection.contains(.annotation(annotation.id)) {
                guard case .text(var text) = annotation.kind else { continue }
                text.appearance = appearance
                _ = try TextLayout.metrics(for: text, style: annotation.style)
                changes[annotation.id] = text
            }
        } catch {
            reportCanvasRenderFailure()
            return false
        }
        endContinuousChange()
        if !changes.isEmpty {
            guard
                edit(
                    "Text Style",
                    { document in
                        for index in document.annotations.indices {
                            if let text = changes[document.annotations[index].id] {
                                document.annotations[index].kind = .text(text)
                            }
                        }
                    })
            else { return false }
        }
        style.textAppearance = appearance
        return true
    }

    func loadSelectedTextAppearance() {
        guard selection.count == 1, let item = selection.first, case .annotation(let id) = item,
            let annotation = document.annotations.first(where: { $0.id == id }), case .text(let text) = annotation.kind
        else { return }
        style.textAppearance = text.resolvedAppearance
        style.fontSize = text.fontSize
        if text.resolvedAppearance.isBoxed { style.textBackgroundColor = annotation.style.fill }
    }
}
