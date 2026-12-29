import AppKit
import Domain
import Features
import Imaging
import UniformTypeIdentifiers

/// The editor canvas (FR-04/05): draws the sanitized base and annotations in document space through
/// `EditorCanvasRenderer` (the export's annotation code), then view-space chrome: crop shade,
/// selection handles, live tool drafts, OCR boxes, ruler, and loupe. Pointer input is converted to
/// document space through the model's viewport before it reaches the model.
///
/// Text is edited in a native `NSTextView` overlay so input methods, accents, emoji, and
/// right-to-left text work, and single-key tool shortcuts never fire while it has focus.
final class EditorCanvasView: NSView, NSTextViewDelegate {
    let model: EditorModel
    weak var actions: (any EditorWindowActions)?

    private var loop: ObservationLoop?
    private var textView: EditorTextView?
    private var textDecorationView: EditorTextDecorationView?
    private var editingSnapshot: EditorTextEditing?
    private var isSpaceDown = false
    private var panAnchor: NSPoint?
    private var trackingArea: NSTrackingArea?
    /// This canvas's own "editor to first draw" interval (A-13), set when its window first shows.
    var firstDrawInterval: LatencyInterval?
    /// Called once, after the first draw that shows the image.
    var onFirstImageDraw: (() -> Void)?
    private var elements: [EditorItemID: EditorAccessibilityElement] = [:]
    private var lastListItems: [EditorListItem] = []
    /// Shown, over a neutral placeholder, while automatic masking runs (FR-06).
    private var maskingIndicator: NSProgressIndicator?
    /// Display-scaled backing caches for interactive redraws; strictly cleared on base/epoch/close (RED-03).
    private var baseBackingCache = EditorCanvasBackingCache()
    private var outputBackingCache = EditorCanvasBackingCache()
    /// Last cursor-affecting inputs; avoids redundant cursor-rect invalidation on every model tick.
    private var lastCursorState: (tool: EditorTool, isSpaceDown: Bool)?

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Canvas", table: "Editor"))
        setAccessibilityHelp(
            String(
                localized:
                    "Use the object list to select objects. Arrow keys move the selection; Shift moves it 10 pixels.",
                table: "Editor"))
        loop = ObservationLoop { [weak self] in self?.modelChanged() }
        registerForDraggedTypes(Self.droppableTypes)
        NotificationCenter.default.addObserver(
            self, selector: #selector(resetTransientPan), name: NSApplication.didResignActiveNotification,
            object: NSApp)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Drop-in import (FR-03)

    /// PNG/JPEG data types; with file URLs, the only drops accepted. Everything goes through the
    /// bounded import path.
    private static let imageDataTypes: [NSPasteboard.PasteboardType] = [
        .png, NSPasteboard.PasteboardType(UTType.jpeg.identifier),
    ]
    static let droppableTypes: [NSPasteboard.PasteboardType] = [.fileURL] + imageDataTypes

    private static let fileURLOptions: [NSPasteboard.ReadingOptionKey: Any] = [
        .urlReadingFileURLsOnly: true,
        .urlReadingContentsConformToTypes: [UTType.png.identifier, UTType.jpeg.identifier],
    ]

    /// The dropped file URL, or the dropped image bytes. Runs only inside the importer's admission,
    /// while the drop is performed: a busy importer rejects before this reads anything, and the
    /// drag pasteboard can change or clear once `performDragOperation` returns. A file URL carries
    /// no bytes; the importer reads the file afterwards.
    private func dropSource(from pasteboard: NSPasteboard) throws(ImportFailure) -> ImportSource {
        if let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: Self.fileURLOptions) as? [URL])?.first {
            return .droppedFile(url)
        }
        for type in Self.imageDataTypes {
            if let data = pasteboard.data(forType: type) { return .droppedData(data) }
        }
        throw .unsupportedFormat
    }

    /// Hovering inspects only the offered types and file URLs; image bytes are never loaded
    /// until `performDragOperation`.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let pasteboard = sender.draggingPasteboard
        let acceptable =
            pasteboard.canReadObject(forClasses: [NSURL.self], options: Self.fileURLOptions)
            || pasteboard.availableType(from: Self.imageDataTypes) != nil
        return acceptable ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard draggingEntered(sender) == .copy else { return false }
        let pasteboard = sender.draggingPasteboard
        guard
            let admission = model.admitDroppedImage(readSource: { () throws(ImportFailure) in
                try self.dropSource(from: pasteboard)
            })
        else { return true }  // refused: the model posted why
        Task { await model.addImageLayer(admitted: admission) }
        return true
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    /// The system focus ring shows while the canvas owns the keyboard. It is drawn just inside
    /// the canvas, so the column edges and the split dividers never clip it.
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        bounds.insetBy(dx: 4, dy: 4).fill()
    }

    // MARK: - Model observation

    private func modelChanged() {
        // Reading these registers them with the observation loop.
        _ = model.document
        let baseImage = model.baseImage
        _ = model.selection
        _ = model.draft
        _ = model.viewport
        _ = model.inspection
        _ = model.ruler
        _ = model.edgeRuler
        _ = model.snapGuides
        _ = model.recognition
        let outputPreview = model.outputPreview
        let showsOutputPreview = model.showsOutputPreview
        _ = model.isPreviewReady
        // Reads the export settings, so a change of those renders the preview again.
        model.scheduleOutputRender()
        _ = model.redactionFill
        let isClosed = model.isClosed
        let privacyEpoch = model.session.privacyEpoch
        let renderSerial = model.renderSerial
        let maskingPending = model.autoRedaction == .pending
        if isClosed || maskingPending {
            baseBackingCache.invalidate()
            outputBackingCache.invalidate()
        } else {
            baseBackingCache.sync(base: baseImage, renderSerial: renderSerial, privacyEpoch: privacyEpoch)
            outputBackingCache.sync(
                base: showsOutputPreview ? outputPreview : nil, renderSerial: renderSerial, privacyEpoch: privacyEpoch)
        }
        syncMaskingIndicator(maskingPending)
        _ = model.tool
        syncTextEditing(model.textEditing)
        needsDisplay = true
        invalidateCursorRectsIfNeeded()
        let items = model.listItems
        if items != lastListItems {
            lastListItems = items
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    private func invalidateCursorRectsIfNeeded() {
        let state = (tool: model.tool, isSpaceDown: isSpaceDown)
        guard lastCursorState?.tool != state.tool || lastCursorState?.isSpaceDown != state.isSpaceDown else { return }
        lastCursorState = state
        window?.invalidateCursorRects(for: self)
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        reportViewport()
        noteFocusRingMaskChanged()
        maskingIndicator?.frame.origin = NSPoint(x: bounds.midX - 16, y: bounds.midY - 40)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportViewport()
    }

    /// The checkerboard's tones depend on the appearance.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        resetTransientPan()
        lastCursorState = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(resetTransientPan), name: NSWindow.didResignKeyNotification, object: window)
            invalidateCursorRectsIfNeeded()
        } else {
            baseBackingCache.invalidate()
            outputBackingCache.invalidate()
        }
        reportViewport()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { resetTransientPan() }
        return resigned
    }

    /// Space's key-up can go to a text editor or another app after keyboard ownership changes.
    /// Drop only transient pan input; native text composition and document gestures stay independent.
    @objc private func resetTransientPan() {
        isSpaceDown = false
        panAnchor = nil
        invalidateCursorRectsIfNeeded()
    }

    private func reportViewport() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        model.setViewportSize(
            Size(width: bounds.width, height: bounds.height), backingScale: Double(window?.backingScaleFactor ?? 2),
            bottomInset: Double(EditorStatusBar.reservedHeight))
        positionTextView()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Drawing

    private var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Neutral, opaque ground: never a translucent window material (FR-13).
        NSColor.underPageBackgroundColor.setFill()
        bounds.fill()
        // Automatic masking is running: no capture pixel is drawn until its masks land (FR-06). A
        // pending text-only redaction draws as usual: its cover is already an opaque mask.
        if model.autoRedaction == .pending { return drawMaskingPlaceholder() }

        let viewport = model.viewport
        let document = model.document
        let shownRect = model.shownRect
        let canvas = viewport.viewRect(shownRect).cg
        let backingScale = max(Double(window?.backingScaleFactor ?? CGFloat(model.backingScale)), 1)
        let targetPixelSize = PixelSize(
            width: max(0, Int((canvas.width * backingScale).rounded())),
            height: max(0, Int((canvas.height * backingScale).rounded())))
        let baseInterpolation: CGInterpolationQuality = model.zoomPercent >= 100 ? .none : .high

        drawCanvasShadow(around: canvas, in: context)
        if canvasNeedsCheckerboard() { drawCheckerboard(in: canvas, context) }
        if !drawDocumentContent(
            document, shownRect: shownRect, viewport: viewport, targetPixelSize: targetPixelSize,
            baseInterpolation: baseInterpolation, in: context)
        {
            clearFailedCanvas(in: context)
            return
        }
        if !model.showsOutputPreview { model.reportCanvasDrawSucceeded() }
        if model.baseImage != nil {
            firstDrawInterval?.end()
            firstDrawInterval = nil
            if let onFirstImageDraw {
                self.onFirstImageDraw = nil
                onFirstImageDraw()
            }
        }

        // Increase Contrast keeps the system separator, which adapts, instead of the faint hairline.
        (increaseContrast ? NSColor.separatorColor : DesignTokens.hairlineNSColor(for: effectiveAppearance))
            .setStroke()
        let border = NSBezierPath(rect: canvas.insetBy(dx: -0.5, dy: -0.5))
        border.lineWidth = 1
        border.stroke()

        if !model.isPreviewReady {
            drawPreviewFailure(over: canvas)
            return
        }

        if !model.showsOutputPreview {
            drawCropShade(document, viewport, context)
            drawRecognizedBoxes(viewport)
            drawSelection(viewport)
            drawSnapGuides(viewport)
            drawDraft(viewport)
            drawRuler(viewport)
            drawEdgeRuler(viewport)
            drawLoupe(viewport)
        }
    }

    private func drawCanvasShadow(around canvas: CGRect, in context: CGContext) {
        guard canvas.width > 1, canvas.height > 1 else { return }
        // Even-odd clip guarantees the elevation shadow touches only `underPageBackgroundColor`
        // outside `canvas`, never transparent checkerboard pixels inside the document.
        context.saveGState()
        let outerMask = CGMutablePath()
        outerMask.addRect(bounds)
        outerMask.addRect(canvas)
        context.addPath(outerMask)
        context.clip(using: .evenOdd)
        context.setShadow(
            offset: CGSize(width: 0, height: -3), blur: 14, color: NSColor.black.withAlphaComponent(0.16).cgColor)
        NSColor.windowBackgroundColor.setFill()
        canvas.fill()
        context.restoreGState()
    }

    private func canvasNeedsCheckerboard() -> Bool {
        let privacyEpoch = model.session.privacyEpoch
        let renderSerial = model.renderSerial
        if model.showsOutputPreview {
            return model.outputPreview.map {
                !outputBackingCache.isOpaque($0, renderSerial: renderSerial, privacyEpoch: privacyEpoch)
            } ?? true
        }
        return model.baseImage.map {
            !baseBackingCache.isOpaque($0, renderSerial: renderSerial, privacyEpoch: privacyEpoch)
        } ?? true
    }

    private func drawDocumentContent(
        _ document: Document, shownRect: Rect<DocumentSpace>, viewport: EditorViewport, targetPixelSize: PixelSize,
        baseInterpolation: CGInterpolationQuality, in context: CGContext
    ) -> Bool {
        let privacyEpoch = model.session.privacyEpoch
        let renderSerial = model.renderSerial
        var succeeded = true
        context.saveGState()
        context.translateBy(x: viewport.offset.x, y: viewport.offset.y)
        context.scaleBy(x: viewport.zoom, y: viewport.zoom)
        if model.showsOutputPreview {
            if let output = model.outputPreview {
                let resolved = outputBackingCache.resolvedImage(
                    for: output, renderSerial: renderSerial, privacyEpoch: privacyEpoch,
                    targetPixelSize: targetPixelSize, interpolation: baseInterpolation)
                context.interpolationQuality = resolved.interpolation
                DrawingPrimitives.drawUpright(resolved.image, in: shownRect.cg, context)
            }
        } else {
            var drawn = document
            if let editing = model.textEditing?.annotationID {
                drawn.annotations.removeAll { $0.id == editing }
            }
            var draftAnnotation: Annotation?
            if case .annotation(let annotation) = model.draft { draftAnnotation = annotation }
            let resolvedBase = model.baseImage.map {
                baseBackingCache.resolvedImage(
                    for: $0, renderSerial: renderSerial, privacyEpoch: privacyEpoch, targetPixelSize: targetPixelSize,
                    interpolation: baseInterpolation)
            }
            do {
                try EditorCanvasRenderer.draw(
                    drawn, base: resolvedBase?.image, calloutBase: model.calloutBaseImage, draft: draftAnnotation,
                    baseInterpolation: resolvedBase?.interpolation ?? baseInterpolation, in: context)
            } catch {
                succeeded = false
            }
        }
        context.restoreGState()
        return succeeded
    }

    private func clearFailedCanvas(in context: CGContext) {
        context.saveGState()
        context.setBlendMode(.copy)
        context.setFillColor(NSColor.underPageBackgroundColor.cgColor)
        context.fill(bounds)
        context.restoreGState()
        model.reportCanvasRenderFailure()
    }

    private func drawMaskingPlaceholder() {
        let text = NSAttributedString(
            string: EditorStrings.maskingPlaceholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        let size = text.size()
        text.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY + 4))
    }

    private func syncMaskingIndicator(_ pending: Bool) {
        if pending, maskingIndicator == nil {
            let indicator = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
            indicator.style = .spinning
            indicator.isIndeterminate = true
            indicator.setAccessibilityLabel(EditorStrings.maskingPlaceholder)
            addSubview(indicator)
            indicator.startAnimation(nil)
            maskingIndicator = indicator
            needsLayout = true
        } else if !pending, let indicator = maskingIndicator {
            indicator.stopAnimation(nil)
            indicator.removeFromSuperview()
            maskingIndicator = nil
        }
    }

    /// The last render failed, so the pixels below may be stale (R2-D12): veil them and say so.
    private func drawPreviewFailure(over canvas: CGRect) {
        let visible = canvas.intersection(bounds)
        guard !visible.isNull else { return }
        NSColor.windowBackgroundColor.withAlphaComponent(0.85).setFill()
        visible.fill()
        let text = NSAttributedString(
            string: EditorStrings.message(.previewFailed),
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium),
                .foregroundColor: NSColor.labelColor,
            ])
        let size = text.size()
        text.draw(at: CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
    }

    private static let lightCheckerboardColor = makeCheckerboardPatternColor(dark: false)
    private static let darkCheckerboardColor = makeCheckerboardPatternColor(dark: true)

    private static func makeCheckerboardPatternColor(dark: Bool) -> NSColor? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard
            let tileContext = CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16 * 4, space: space,
                bitmapInfo: bitmapInfo)
        else { return nil }
        tileContext.setFillColor(NSColor(white: dark ? 0.22 : 0.93, alpha: 1).cgColor)
        tileContext.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        tileContext.setFillColor(NSColor(white: dark ? 0.15 : 0.82, alpha: 1).cgColor)
        tileContext.fill([CGRect(x: 0, y: 0, width: 8, height: 8), CGRect(x: 8, y: 8, width: 8, height: 8)])
        guard let tileImage = tileContext.makeImage() else { return nil }
        return NSColor(patternImage: NSImage(cgImage: tileImage, size: NSSize(width: 16, height: 16)))
    }

    private func drawCheckerboard(in rect: CGRect, _ context: CGContext) {
        let visible = rect.intersection(bounds)
        guard !visible.isNull else { return }
        context.saveGState()
        context.clip(to: visible)
        // On screen only, in the view's appearance: exports, pins and the color picker read the
        // document's pixels, never this view.
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        if let pattern = dark ? Self.darkCheckerboardColor : Self.lightCheckerboardColor {
            context.setPatternPhase(.zero)
            pattern.setFill()
            visible.fill()
        } else {
            NSColor(white: dark ? 0.22 : 0.93, alpha: 1).setFill()
            visible.fill()
        }
        context.restoreGState()
    }

    private func drawCropShade(_ document: Document, _ viewport: EditorViewport, _ context: CGContext) {
        guard document.crop != nil else { return }
        let canvas = viewport.viewRect(document.canvasRect).cg
        let content = viewport.viewRect(document.contentRect).cg
        context.saveGState()
        context.addRect(canvas)
        context.addRect(content)
        context.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        context.fillPath(using: .evenOdd)
        context.restoreGState()
        strokeDashed(content, color: .white)
    }

    private func drawRecognizedBoxes(_ viewport: EditorViewport) {
        guard case .recognized(let lines, _) = model.recognition else { return }
        for line in lines {
            strokeDashed(viewport.viewRect(line.box).cg, color: .controlAccentColor)
        }
    }

    private func drawSelection(_ viewport: EditorViewport) {
        let width: CGFloat = increaseContrast ? 2 : 1
        for item in model.selection {
            guard let frame = model.frame(of: item) else { continue }
            let rect = viewport.viewRect(frame).cg.insetBy(dx: -2, dy: -2)
            let path = NSBezierPath(rect: rect)
            path.lineWidth = width + 2
            NSColor.white.setStroke()
            path.stroke()
            path.lineWidth = width
            NSColor.controlAccentColor.setStroke()
            path.stroke()
        }
        model.handlesDrawnWithIncreasedContrast = increaseContrast
        let size = CGFloat(EditorModel.handleSquareSide(increasedContrast: increaseContrast))
        for handle in model.selectionHandles {
            let center = viewport.viewPoint(handle.point)
            let rect = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
            let path =
                handle.handle == .start || handle.handle == .end ? NSBezierPath(ovalIn: rect) : NSBezierPath(rect: rect)
            NSColor.white.setFill()
            path.fill()
            path.lineWidth = CGFloat(EditorModel.handleLineWidth(increasedContrast: increaseContrast))
            (increaseContrast ? NSColor.black : NSColor.controlAccentColor).setStroke()
            path.stroke()
        }
    }

    private func drawDraft(_ viewport: EditorViewport) {
        switch model.draft {
        case .region(let tool, let rect):
            let view = viewport.viewRect(rect).cg
            if tool == .redact {
                model.redactionFill.nsColor(alpha: 1).setFill()
                view.fill()
            }
            strokeDashed(view, color: .controlAccentColor)
            drawLabel(EditorStrings.name(tool), at: CGPoint(x: view.minX, y: view.maxY + 4))
        case .marquee(let rect):
            strokeDashed(viewport.viewRect(rect).cg, color: .controlAccentColor)
        case .annotation, nil:
            break
        }
    }

    private func drawRuler(_ viewport: EditorViewport) {
        guard let ruler = model.ruler, model.tool == .ruler else { return }
        let a = viewport.viewPoint(ruler.start), b = viewport.viewPoint(ruler.end)
        let path = NSBezierPath()
        path.move(to: CGPoint(x: a.x, y: a.y))
        path.line(to: CGPoint(x: b.x, y: b.y))
        path.lineWidth = 3
        NSColor.white.setStroke()
        path.stroke()
        path.lineWidth = 1
        NSColor.controlAccentColor.setStroke()
        path.stroke()
        for p in [a, b] {
            let dot = NSBezierPath(ovalIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
            NSColor.controlAccentColor.setFill()
            dot.fill()
        }
        drawLabel(EditorFormat.measurement(ruler), at: CGPoint(x: (a.x + b.x) / 2 + 8, y: (a.y + b.y) / 2 + 8))
    }

    private func drawSnapGuides(_ viewport: EditorViewport) {
        guard !model.snapGuides.isEmpty else { return }
        for guide in model.snapGuides {
            let a = viewport.viewPoint(
                guide.axis == .vertical
                    ? Point(x: guide.position, y: guide.start) : Point(x: guide.start, y: guide.position))
            let b = viewport.viewPoint(
                guide.axis == .vertical
                    ? Point(x: guide.position, y: guide.end) : Point(x: guide.end, y: guide.position))
            let path = NSBezierPath()
            path.move(to: CGPoint(x: a.x, y: a.y))
            path.line(to: CGPoint(x: b.x, y: b.y))
            path.lineWidth = increaseContrast ? 3 : 2
            NSColor.white.withAlphaComponent(0.85).setStroke()
            path.stroke()
            path.lineWidth = increaseContrast ? 1.5 : 1
            NSColor.controlAccentColor.setStroke()
            path.stroke()
        }
    }

    private func drawEdgeRuler(_ viewport: EditorViewport) {
        guard let edge = model.edgeRuler, model.tool == .ruler else { return }
        let left = viewport.viewPoint(Point(x: Double(edge.leftEdge), y: Double(edge.originY)))
        let right = viewport.viewPoint(Point(x: Double(edge.rightEdge), y: Double(edge.originY)))
        let top = viewport.viewPoint(Point(x: Double(edge.originX), y: Double(edge.topEdge)))
        let bottom = viewport.viewPoint(Point(x: Double(edge.originX), y: Double(edge.bottomEdge)))
        let path = NSBezierPath()
        path.move(to: CGPoint(x: left.x, y: left.y))
        path.line(to: CGPoint(x: right.x, y: right.y))
        path.move(to: CGPoint(x: top.x, y: top.y))
        path.line(to: CGPoint(x: bottom.x, y: bottom.y))
        path.lineWidth = 3
        NSColor.white.setStroke()
        path.stroke()
        path.lineWidth = 1
        NSColor.controlAccentColor.setStroke()
        path.stroke()
        let label: String
        if let scale = model.measurementPointScale, scale > 0 {
            let wPt = Int((Double(edge.horizontalSpan) / scale).rounded())
            let hPt = Int((Double(edge.verticalSpan) / scale).rounded())
            label = "\(edge.horizontalSpan) × \(edge.verticalSpan) px (\(wPt) × \(hPt) pt)"
        } else {
            label = "\(edge.horizontalSpan) × \(edge.verticalSpan) px"
        }
        let origin = viewport.viewPoint(Point(x: Double(edge.originX), y: Double(edge.originY)))
        drawLabel(label, at: CGPoint(x: origin.x + 8, y: origin.y + 8))
    }

    private func drawLoupe(_ viewport: EditorViewport) {
        guard model.tool == .loupe, let loupe = model.loupe(radius: 7),
            let context = NSGraphicsContext.current?.cgContext
        else { return }
        let cell: CGFloat = 8
        let side = CGFloat(15) * cell
        let pixel = viewport.viewPoint(Point(x: Double(loupe.centerX) + 1, y: Double(loupe.centerY) + 1))
        var origin = CGPoint(x: pixel.x + 16, y: pixel.y + 16)
        if origin.x + side > bounds.maxX { origin.x = pixel.x - 16 - side }
        if origin.y + side + 22 > bounds.maxY { origin.y = pixel.y - 16 - side - 22 }
        let frame = CGRect(origin: origin, size: CGSize(width: side, height: side))
        NSColor.windowBackgroundColor.setFill()
        frame.insetBy(dx: -2, dy: -2).fill()
        // The crop may be clamped at an image edge: place it relative to the inspected pixel.
        let imageRect = CGRect(
            x: frame.minX + CGFloat(loupe.originX - (loupe.centerX - 7)) * cell,
            y: frame.minY + CGFloat(loupe.originY - (loupe.centerY - 7)) * cell,
            width: CGFloat(loupe.image.width) * cell, height: CGFloat(loupe.image.height) * cell)
        context.saveGState()
        context.clip(to: frame)
        context.interpolationQuality = .none
        DrawingPrimitives.drawUpright(loupe.image, in: imageRect, context)
        context.restoreGState()
        NSColor.black.withAlphaComponent(0.15).setStroke()
        for i in 0...15 {
            let offset = CGFloat(i) * cell
            NSBezierPath.strokeLine(
                from: CGPoint(x: frame.minX + offset, y: frame.minY), to: CGPoint(x: frame.minX + offset, y: frame.maxY)
            )
            NSBezierPath.strokeLine(
                from: CGPoint(x: frame.minX, y: frame.minY + offset), to: CGPoint(x: frame.maxX, y: frame.minY + offset)
            )
        }
        let center = CGRect(x: frame.minX + 7 * cell, y: frame.minY + 7 * cell, width: cell, height: cell)
        let marker = NSBezierPath(rect: center)
        marker.lineWidth = 2
        NSColor.white.setStroke()
        marker.stroke()
        marker.lineWidth = 1
        NSColor.black.setStroke()
        marker.stroke()
        NSColor.separatorColor.setStroke()
        NSBezierPath(rect: frame).stroke()
        if let sample = model.inspection {
            drawLabel(
                String(localized: "\(sample.x), \(sample.y)  \(sample.hex)", table: "Editor"),
                at: CGPoint(x: frame.minX, y: frame.maxY + 4))
        }
    }

    private func strokeDashed(_ rect: CGRect, color: NSColor) {
        let path = NSBezierPath(rect: rect)
        path.lineWidth = increaseContrast ? 2 : 1
        NSColor.white.setStroke()
        path.stroke()
        path.setLineDash([4, 3], count: 2, phase: 0)
        color.setStroke()
        path.stroke()
    }

    private func drawLabel(_ text: String, at point: CGPoint) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]
        let string = NSAttributedString(string: text, attributes: attributes)
        let size = string.size()
        var origin = point
        origin.x = min(max(origin.x, bounds.minX + 4), bounds.maxX - size.width - 12)
        origin.y = min(max(origin.y, bounds.minY + 4), bounds.maxY - size.height - 8)
        let background = CGRect(x: origin.x - 4, y: origin.y - 2, width: size.width + 8, height: size.height + 4)
        NSColor.windowBackgroundColor.withAlphaComponent(increaseContrast ? 1 : 0.92).setFill()
        NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
        NSColor.separatorColor.setStroke()
        NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).stroke()
        string.draw(at: origin)
    }

    // MARK: - Pointer

    private func documentPoint(_ event: NSEvent) -> Point<DocumentSpace> {
        let p = convert(event.locationInWindow, from: nil)
        return model.viewport.documentPoint(Point(x: p.x, y: p.y))
    }

    private func modifiers(_ event: NSEvent) -> EditorModifiers {
        var result: EditorModifiers = []
        if event.modifierFlags.contains(.shift) { result.insert(.shift) }
        if event.modifierFlags.contains(.option) { result.insert(.option) }
        if event.modifierFlags.contains(.command) { result.insert(.command) }
        return result
    }

    override func mouseDown(with event: NSEvent) {
        finishTextEditing(commit: true)
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if isSpaceDown || model.tool == .hand {
            panAnchor = p
            NSCursor.closedHand.set()
            return
        }
        let point = documentPoint(event)
        if event.clickCount == 2, model.tool == .select, let item = model.item(at: point),
            case .annotation(let id) = item, model.kind(of: item) == .text
        {
            model.beginEditingText(id)
            return
        }
        model.pointerDown(at: point, modifiers: modifiers(event))
    }

    override func mouseDragged(with event: NSEvent) {
        if let anchor = panAnchor {
            let p = convert(event.locationInWindow, from: nil)
            model.pan(dx: p.x - anchor.x, dy: p.y - anchor.y)
            panAnchor = p
            return
        }
        model.pointerDragged(to: documentPoint(event), modifiers: modifiers(event))
    }

    /// Shift, Option or Command pressed or released while the pointer stands still.
    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard model.isPointerGestureActive, let window else { return }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        model.pointerDragged(
            to: model.viewport.documentPoint(Point(x: p.x, y: p.y)), modifiers: modifiers(event))
    }

    override func mouseUp(with event: NSEvent) {
        if panAnchor != nil {
            panAnchor = nil
            cursor().set()
            return
        }
        model.pointerUp(at: documentPoint(event), modifiers: modifiers(event))
    }

    override func mouseMoved(with event: NSEvent) {
        model.pointerMoved(to: documentPoint(event))
    }

    override func scrollWheel(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        model.scrollWheel(
            EditorScrollWheel(
                deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                isPrecise: event.hasPreciseScrollingDeltas,
                isMouseWheel: event.phase.isEmpty && event.momentumPhase.isEmpty,
                command: event.modifierFlags.contains(.command), option: event.modifierFlags.contains(.option)),
            at: Point(x: p.x, y: p.y))
    }

    override func magnify(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        model.setZoom(model.viewport.zoom * (1 + event.magnification), anchor: Point(x: p.x, y: p.y))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = documentPoint(event)
        if let item = model.item(at: point), !model.selection.contains(item) { model.select(item) }
        guard !model.selection.isEmpty, model.textEditing == nil else { return nil }
        return EditorArrangeCommand.contextMenu(for: model)
    }

    // The standard Edit items reach the canvas through the responder chain. Their ⌘ shortcuts never
    // get here: `performKeyEquivalent` takes them first, so one key press acts once.

    /// Edit › Delete removes the selection, like the Delete key.
    @objc func delete(_ sender: Any?) {
        model.deleteSelection()
    }

    /// Edit › Undo, like ⌘Z: while text is being edited it undoes the typing.
    @objc func undo(_ sender: Any?) {
        if let textView { textView.undoManager?.undo() } else { model.undo() }
    }

    /// Edit › Redo, like ⇧⌘Z.
    @objc func redo(_ sender: Any?) {
        if let textView { textView.undoManager?.redo() } else { model.redo() }
    }

    /// Edit › Select All, like ⌘A. Text being edited handles its own Select All first.
    override func selectAll(_ sender: Any?) {
        model.selectAll()
    }

    /// Edit › Copy copies the image, like ⌘C and the toolbar's Copy.
    @objc func copy(_ sender: Any?) {
        actions?.copyImage()
    }

    // MARK: - Cursor

    private func cursor() -> NSCursor {
        if isSpaceDown || model.tool == .hand { return .openHand }
        switch model.tool {
        case .select: return .arrow
        case .text: return .iBeam
        default: return .crosshair
        }
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: cursor())
    }

    override func cursorUpdate(with event: NSEvent) {
        cursor().set()
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        switch event.keyCode {
        case 49:  // Space: hold to pan
            if !isSpaceDown {
                isSpaceDown = true
                invalidateCursorRectsIfNeeded()
                cursor().set()
            }
            return
        case 51, 117:  // Delete, Forward Delete
            model.deleteSelection()
            return
        case 123, 124, 125, 126:  // Arrow keys: nudge 1 px, Shift 10 px
            let step = event.modifierFlags.contains(.shift) ? 10.0 : 1.0
            let dx = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
            let dy = event.keyCode == 126 ? -step : event.keyCode == 125 ? step : 0
            model.nudgeSelection(dx: dx, dy: dy)
            return
        case 53:  // Escape
            // Also a press that has not moved anything yet: the drag that follows is canceled too.
            if model.isPointerGestureActive || model.session.isGrouping {
                model.cancelGesture()
            } else if !model.selection.isEmpty {
                model.clearSelection()
            } else {
                model.selectTool(.select)
            }
            return
        case 36, 76:  // Return, Enter: edit selected text, or attach a note to a shape/arrow/line
            if model.selection.count == 1, let item = model.selection.first, case .annotation(let id) = item,
                model.kind(of: item) == .text
            {
                model.beginEditingText(id)
                return
            }
            if model.beginNoteForSelection() {
                return
            }
        default:
            break
        }
        if flags.isEmpty, let characters = event.charactersIgnoringModifiers, characters.count == 1,
            let key = characters.first, let tool = EditorTool.forShortcut(key)
        {
            model.selectTool(tool)
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            isSpaceDown = false
            invalidateCursorRectsIfNeeded()
            cursor().set()
            return
        }
        super.keyUp(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
            event.modifierFlags.intersection([.command, .control, .option]) == .command,
            let key = event.charactersIgnoringModifiers?.lowercased()
        else { return super.performKeyEquivalent(with: event) }
        let shift = event.modifierFlags.contains(.shift)
        switch key {
        case "z" where shift: model.redo()
        case "z": model.undo()
        case "d": model.duplicateSelection()
        case "a": model.selectAll()
        case "0": model.zoomToFit()
        case "1": model.zoomToActualPixels()
        case "=", "+": model.zoomIn()
        case "-": model.zoomOut()
        case "c": actions?.copyImage()
        case "s": actions?.saveImage()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    // MARK: - Text editing

    private func syncTextEditing(_ editing: EditorTextEditing?) {
        guard let editing else {
            if let textView {
                self.textView = nil
                editingSnapshot = nil
                textDecorationView?.removeFromSuperview()
                textDecorationView = nil
                textView.removeFromSuperview()
            }
            return
        }
        if textView == nil || editingSnapshot != editing {
            textView?.removeFromSuperview()
            textDecorationView?.removeFromSuperview()
            textDecorationView = nil
            // Fix the native engine at creation: TextKit 2 left resized wrapped glyph surfaces stale.
            let view = EditorTextView(usingTextLayoutManager: false)
            view.delegate = self
            view.string = editing.initialString
            view.isRichText = false
            view.allowsUndo = true
            view.drawsBackground = false
            view.textContainerInset = .zero
            view.textContainer?.lineFragmentPadding = 0
            view.isHorizontallyResizable = true
            view.isVerticallyResizable = true
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.focusRingType = .exterior
            view.setAccessibilityLabel(String(localized: "Text annotation", table: "Editor"))
            view.onFinish = { [weak self] in self?.finishTextEditing(commit: true) }
            addSubview(view)
            if editing.appearance.isBoxed {
                let decoration = EditorTextDecorationView(frame: .zero)
                decoration.onRenderFailure = { [weak self] in
                    self?.textView?.isHidden = true
                    self?.textDecorationView?.isHidden = true
                    self?.model.reportCanvasRenderFailure()
                }
                addSubview(decoration, positioned: .below, relativeTo: view)
                textDecorationView = decoration
            }
            textView = view
            editingSnapshot = editing
            positionTextView()
            if editing.appearance == .outlined, !view.isHidden, let font = view.font {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: NSColor.white,
                    .strokeColor: editing.color.nsColor(),
                    .strokeWidth: -editing.annotationStyle.lineWidth / editing.fontSize * 100,
                ]
                // Initialize once before input; replacing attributes during zoom would disturb IME composition.
                view.textStorage?.addAttributes(
                    attributes, range: NSRange(location: 0, length: view.string.utf16.count))
                view.typingAttributes = attributes
            }
            window?.makeFirstResponder(view)
            view.selectAll(nil)
        } else {
            positionTextView()
        }
    }

    private func positionTextView() {
        guard let textView, let editing = editingSnapshot else { return }
        let viewport = model.viewport
        let zoom = viewport.zoom
        let wrappingWidth = editing.maxWidth.map { $0 * zoom }
        do {
            if let wrappingWidth, !wrappingWidth.isFinite || wrappingWidth <= 0 {
                throw TextLayoutError.invalidGeometry
            }
            if editing.appearance == .outlined {
                let percentage = editing.annotationStyle.lineWidth / editing.fontSize * 100
                guard percentage.isFinite, percentage >= 0 else { throw TextLayoutError.invalidGeometry }
            }
            textView.setPresentationFont(
                try TextLayout.nativeFont(for: editing.appearance, size: editing.fontSize * zoom))
        } catch {
            textView.isHidden = true
            textView.isEditable = false
            textDecorationView?.isHidden = true
            model.reportCanvasRenderFailure()
            return
        }
        textView.isHidden = false
        textView.isEditable = true
        textView.textColor = editing.appearance == .outlined ? .white : editing.color.nsColor(alpha: 1)
        textView.insertionPointColor = .labelColor
        let origin = viewport.viewPoint(editing.origin)
        let height = editing.fontSize * zoom * 1.3
        textView.isHorizontallyResizable = wrappingWidth == nil
        textView.minSize = NSSize(width: wrappingWidth ?? max(24, editing.fontSize * zoom), height: height)
        textView.maxSize = NSSize(
            width: wrappingWidth ?? CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(
            width: wrappingWidth ?? CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        if let wrappingWidth {
            textView.setFrameSize(NSSize(width: wrappingWidth, height: max(height, textView.frame.height)))
        }
        textView.setFrameOrigin(NSPoint(x: origin.x, y: origin.y))
        textView.sizeToFit()
        positionTextDecoration()
    }

    private func positionTextDecoration() {
        guard let textDecorationView, let textView, let editing = editingSnapshot else { return }
        let text = Annotation.TextContent(
            origin: editing.origin, string: textView.string, fontSize: editing.fontSize,
            maxWidth: editing.maxWidth, appearance: editing.appearance)
        do {
            try textDecorationView.update(text, style: editing.annotationStyle, viewport: model.viewport)
        } catch {
            textDecorationView.isHidden = true
            textView.isHidden = true
            textView.isEditable = false
            model.reportCanvasRenderFailure()
        }
    }

    func textDidChange(_ notification: Notification) {
        textView?.sizeToFit()
        positionTextDecoration()
    }

    func textDidEndEditing(_ notification: Notification) {
        finishTextEditing(commit: true, restoreFocus: false)
    }

    /// Commits (or cancels) the text being edited. Safe to call when nothing is being edited.
    func finishTextEditing(commit: Bool, restoreFocus: Bool = true) {
        guard let textView else { return }
        let string = textView.string
        self.textView = nil
        editingSnapshot = nil
        textDecorationView?.removeFromSuperview()
        textDecorationView = nil
        textView.removeFromSuperview()
        if commit { model.commitTextEditing(string) } else { model.cancelTextEditing() }
        if restoreFocus { window?.makeFirstResponder(self) }
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityChildren() -> [Any]? {
        let viewport = model.viewport
        var current: [EditorItemID: EditorAccessibilityElement] = [:]
        var result: [Any] = []
        for item in model.listItems {
            let id = item.id
            let element =
                elements[id]
                ?? EditorAccessibilityElement { [weak self] in
                    self?.model.select(id)
                }
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.image)
            element.setAccessibilityRoleDescription(String(localized: "canvas object", table: "Editor"))
            var label = EditorStrings.label(item)
            if let badge = EditorStrings.securityBadge(item.kind) { label += ", " + badge }
            element.setAccessibilityLabel(label)
            element.setAccessibilityValue(EditorFormat.frame(item.frame))
            element.setAccessibilitySelected(model.selection.contains(item.id))
            element.setAccessibilityFrameInParentSpace(viewport.viewRect(item.frame).cg)
            current[id] = element
            result.append(element)
        }
        elements = current
        if let textView { result.append(textView) }
        if let maskingIndicator { result.append(maskingIndicator) }
        return result
    }
}

/// An accessibility element for one canvas object; pressing it selects the object.
/// `NSAccessibilityElement` is not main-actor isolated, so this subclass is `nonisolated`;
/// AppKit delivers accessibility actions on the main thread, which `assumeIsolated` checks.
nonisolated final class EditorAccessibilityElement: NSAccessibilityElement {
    private let onPress: @MainActor @Sendable () -> Void

    init(onPress: @escaping @MainActor @Sendable () -> Void) {
        self.onPress = onPress
        super.init()
    }

    override func accessibilityPerformPress() -> Bool {
        let press = onPress
        MainActor.assumeIsolated { press() }
        return true
    }
}

/// The text overlay. Handles the standard editing key equivalents itself so they work whether
/// or not a main menu provides them, and ends editing on Escape or ⌘Return.
final class EditorTextView: NSTextView {
    var onFinish: (() -> Void)?
    private var presentationFont: NSFont?

    func setPresentationFont(_ font: NSFont) {
        presentationFont = font
        self.font = font
        restorePresentationFont()
    }

    private func restorePresentationFont() {
        guard let presentationFont else { return }
        textStorage?.addAttribute(
            .font, value: presentationFont, range: NSRange(location: 0, length: string.utf16.count))
        typingAttributes[.font] = presentationFont
        sizeToFit()
    }

    override func unmarkText() {
        super.unmarkText()
        // AppKit restores pre-composition attributes, which may predate a viewport zoom.
        restorePresentationFont()
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        super.insertText(insertString, replacementRange: replacementRange)
        restorePresentationFont()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
            event.modifierFlags.intersection([.command, .control, .option]) == .command,
            let key = event.charactersIgnoringModifiers?.lowercased()
        else { return super.performKeyEquivalent(with: event) }
        let shift = event.modifierFlags.contains(.shift)
        switch key {
        case "c": copy(nil)
        case "x": cut(nil)
        case "v": pasteAsPlainText(nil)
        case "a": selectAll(nil)
        case "z" where shift: undoManager?.redo()
        case "z": undoManager?.undo()
        case "\r": onFinish?()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        onFinish?()
    }
}

/// The Edit items the canvas handles are enabled as their toolbar buttons and keys would act.
extension EditorCanvasView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(delete(_:)): !model.selection.isEmpty && model.textEditing == nil
        case #selector(undo(_:)): textView.map { $0.undoManager?.canUndo == true } ?? model.canUndo
        case #selector(redo(_:)): textView.map { $0.undoManager?.canRedo == true } ?? model.canRedo
        case #selector(copy(_:)): model.canStartExport
        default: true
        }
    }
}

/// Builds a menu item that runs a closure. The item keeps its target alive through
/// `representedObject` (the `target` reference itself is weak).
enum ClosureMenuItem {
    private final class Target: NSObject {
        let handler: () -> Void

        init(_ handler: @escaping () -> Void) {
            self.handler = handler
        }

        @objc func run() { handler() }
    }

    static func make(_ title: String, handler: @escaping () -> Void) -> NSMenuItem {
        let target = Target(handler)
        let item = NSMenuItem(title: title, action: #selector(Target.run), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        return item
    }
}
