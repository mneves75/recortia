import Domain
import Foundation

// Pointer gestures, text editing, and viewport commands. Every pointer location is already in
// document space. One gesture (down … up) is at most one undo step: creation tools commit once on
// release, and move/resize run inside a session group (EDIT-01).
extension EditorModel {
    /// Drags shorter than this many view points count as clicks.
    static let clickSlop = 3.0

    public func pointerDown(at p: Point<DocumentSpace>, modifiers: EditorModifiers = []) {
        guard !isClosed, admitsAction(), textEditing == nil, p.isFinite else { return }
        // Beginning text input keeps an open adjustment; committing the text closes it.
        if tool != .select && tool != .text && !(tool == .arrow && style.curvedArrows) { endContinuousChange() }
        cancelGesture()
        // Output Preview is read-only and shows no selection, handles or drafts: only panning and
        // color picking work there (R4-04, F-04).
        if showsOutputPreview, tool != .hand, tool != .colorPicker { return }
        switch tool {
        case .hand:
            break
        case .select:
            beginSelectGesture(at: p, modifiers: modifiers)
        case .text:
            if let item = item(at: p), case .annotation(let id) = item,
                let annotation = document.annotations.first(where: { $0.id == id }), case .text = annotation.kind
            {
                beginEditingText(id)
            } else {
                textEditing = EditorTextEditing(
                    annotationID: nil, origin: p, initialString: "", fontSize: style.fontSize,
                    annotationStyle: style.textAnnotationStyle, maxWidth: nil, appearance: style.textAppearance)
            }
        case .step:
            let step = Annotation(
                kind: .step(
                    center: p, number: document.annotations.nextStepNumber(startingAt: style.stepStartNumber),
                    style: style.stepStyle == .filled ? nil : style.stepStyle),
                style: style.annotationStyle)
            // Placing a step and dragging it into position is one gesture and one undo step.
            session.beginGroup("Step")
            if edit("Step", { $0.annotations.append(step) }) {
                selection = [.annotation(step.id)]
                gesture = .move(items: [.annotation(step.id)], start: p, original: session.document)
            } else {
                session.endGroup()
                releaseUnreachableAssets()
                noteUndoEvictionIfNeeded()
            }
        case .loupe:
            inspect(at: p)
            gesture = .sample
        case .colorPicker:
            pickColor(at: p)
            gesture = .sample
        case .ruler:
            let anchor = Self.snapped(p)
            edgeRuler = nil
            ruler = measurement(from: anchor, to: anchor)
            gesture = .ruler(rawStart: p, anchor: anchor)
        case .crop, .arrow, .line, .rectangle, .ellipse, .freehand, .highlighter, .redact, .blur, .pixelate, .erase,
            .spotlight, .magnifier:
            gesture = .create(tool: tool, start: p, points: [p])
            updateDraft(tool: tool, start: p, points: [p], current: p, modifiers: modifiers)
        }
    }

    public func pointerDragged(to p: Point<DocumentSpace>, modifiers: EditorModifiers = []) {
        guard !isClosed, p.isFinite else { return }
        switch gesture {
        case .idle:
            break
        case .create(let tool, let start, let points):
            dragCreate(tool: tool, start: start, points: points, to: p, modifiers: modifiers)
        case .move(let items, let start, let original):
            dragMove(items: items, start: start, original: original, to: p, modifiers: modifiers)
        case .resize(let item, let handle, let frame, let original, let start, let anchor):
            dragResize(
                item: item, handle: handle, frame: frame, original: original, start: start, anchor: anchor,
                to: p, modifiers: modifiers)
        case .marquee(let start, let initial):
            dragMarquee(from: start, initial: initial, to: p)
        case .ruler(let rawStart, let anchor):
            if !isWithinClick(p, of: rawStart) { edgeRuler = nil }
            ruler = measurement(from: anchor, to: Self.snapped(p))
        case .sample:
            if tool == .loupe { inspect(at: p) } else if tool == .colorPicker { pickColor(at: p) }
        }
    }

    private func dragCreate(
        tool: EditorTool, start: Point<DocumentSpace>, points: [Point<DocumentSpace>],
        to p: Point<DocumentSpace>, modifiers: EditorModifiers
    ) {
        var nextPoints = points
        if tool == .freehand || tool == .highlighter || tool == .arrow {
            if let last = nextPoints.last, hypot(last.x - p.x, last.y - p.y) >= viewport.documentLength(0.5) {
                nextPoints.append(p)
            }
            gesture = .create(tool: tool, start: start, points: nextPoints)
        }
        updateDraft(tool: tool, start: start, points: nextPoints, current: p, modifiers: modifiers)
        if isDrawingCover { environment.export.revokeLibraryCopy(of: session.document.id) }
    }

    private func dragMove(
        items: [EditorItemID], start: Point<DocumentSpace>, original: Document,
        to p: Point<DocumentSpace>, modifiers: EditorModifiers
    ) {
        guard !isWithinClick(p, of: start) else {
            snapGuides = []
            return replaceDocumentInGesture("Move", with: original)
        }
        var dx = p.x - start.x, dy = p.y - start.y
        let (lockX, lockY) = axisLocks(dx: &dx, dy: &dy, shift: modifiers.contains(.shift))
        if !modifiers.contains(.command), let movingFrame = combinedFrame(of: items, in: original) {
            let siblings = siblingFrames(excluding: Set(items), in: original)
            let snap = CanvasSnapping.snapMove(
                moving: movingFrame.offsetBy(dx: dx, dy: dy), canvasSize: original.canvasSize, siblings: siblings)
            if !lockX { dx += snap.dx }
            if !lockY { dy += snap.dy }
            snapGuides = snap.guides.filter { ($0.axis == .vertical && !lockX) || ($0.axis == .horizontal && !lockY) }
        } else {
            snapGuides = []
        }
        do {
            // The same path as every edit (R2).
            let moved = try Self.applying(
                { try Self.translate(&$0, items: items, dx: dx, dy: dy) }, to: original
            ).updated
            replaceDocumentInGesture("Move", with: moved)
        } catch {
            if error is ArrowGeometryFailure { post(.arrowGeometryRefused) }
        }
    }

    private func axisLocks(dx: inout Double, dy: inout Double, shift: Bool) -> (lockX: Bool, lockY: Bool) {
        guard shift else { return (false, false) }
        if abs(dx) > abs(dy) {
            dy = 0
            return (false, true)
        }
        dx = 0
        return (true, false)
    }

    private func dragResize(
        item: EditorItemID, handle: EditorHandle, frame: Rect<DocumentSpace>, original: Document,
        start: Point<DocumentSpace>, anchor: Point<DocumentSpace>, to p: Point<DocumentSpace>,
        modifiers: EditorModifiers
    ) {
        // Back at the press point the resize minimum or snapping could still alter the object,
        // so the original snapshot is restored exactly (no re-bind, no history).
        guard !isWithinClick(p, of: start) else {
            snapGuides = []
            return replaceDocumentInGesture("Resize", with: original)
        }
        var target = Point<DocumentSpace>(x: anchor.x + p.x - start.x, y: anchor.y + p.y - start.y)
        let candidateGuides = resizeSnapTarget(
            &target, item: item, handle: handle, frame: frame, original: original, modifiers: modifiers)
        let resized: Document
        do {
            resized = try Self.applying(
                { try resize(&$0, item: item, handle: handle, frame: frame, to: target, modifiers: modifiers) },
                to: original
            ).updated
        } catch {
            if error is ArrowGeometryFailure { post(.arrowGeometryRefused) }
            return
        }
        // Only display resize guides that the constrained resulting frame actually reaches (P2-7).
        if let finalFrame = combinedFrame(of: [item], in: resized) {
            snapGuides = candidateGuides.filter { Self.guideMatchesFrame($0, frame: finalFrame) }
        } else {
            snapGuides = []
        }
        replaceDocumentInGesture("Resize", with: resized)
    }

    private func resizeSnapTarget(
        _ target: inout Point<DocumentSpace>, item: EditorItemID, handle: EditorHandle,
        frame: Rect<DocumentSpace>, original: Document, modifiers: EditorModifiers
    ) -> [CanvasSnapGuide] {
        guard !modifiers.contains(.command), handle != .bend else { return [] }
        let siblings = siblingFrames(excluding: [item], in: original)
        var guides: [CanvasSnapGuide] = []
        if handle != .top && handle != .bottom {
            let hit = CanvasSnapping.snapCoordinate(
                target.x, axis: .vertical, crossMin: frame.minY, crossMax: frame.maxY,
                canvasSize: original.canvasSize, siblings: siblings)
            target.x = hit.value
            if let g = hit.guide { guides.append(g) }
        }
        if handle != .left && handle != .right {
            let hit = CanvasSnapping.snapCoordinate(
                target.y, axis: .horizontal, crossMin: frame.minX, crossMax: frame.maxX,
                canvasSize: original.canvasSize, siblings: siblings)
            target.y = hit.value
            if let g = hit.guide { guides.append(g) }
        }
        return guides
    }

    private static func guideMatchesFrame(_ guide: CanvasSnapGuide, frame: Rect<DocumentSpace>) -> Bool {
        switch guide.axis {
        case .vertical: abs(frame.minX - guide.position) < 1e-3 || abs(frame.maxX - guide.position) < 1e-3
        case .horizontal: abs(frame.minY - guide.position) < 1e-3 || abs(frame.maxY - guide.position) < 1e-3
        }
    }

    private func dragMarquee(from start: Point<DocumentSpace>, initial: Set<EditorItemID>, to p: Point<DocumentSpace>) {
        let rect = Rect<DocumentSpace>(spanning: start, p)
        draft = .marquee(rect)
        let hits = listItems.filter { $0.frame.intersects(rect) }.map(\.id)
        selection = initial.union(hits)
        loadSelectedTextAppearance()
    }

    public func pointerUp(at p: Point<DocumentSpace>, modifiers: EditorModifiers = []) {
        guard !isClosed else { return }
        if p.isFinite { pointerDragged(to: p, modifiers: modifiers) }
        let finished = gesture
        settleTransformGesture()
        gesture = .idle
        draft = nil
        snapGuides = []
        switch finished {
        case .create(let tool, let start, let points):
            commitCreation(tool: tool, start: start, points: points, end: p.isFinite ? p : start, modifiers: modifiers)
        case .ruler(let rawStart, _):
            if p.isFinite, isWithinClick(p, of: rawStart) {
                measureEdges(at: p)
            }
        case .move, .resize, .idle, .marquee, .sample:
            break
        }
    }

    /// Whether `p` is still within a click's slop of the press point `start`, measured in view
    /// points: the viewport cannot change during a gesture, so this is pointer travel on screen.
    private func isWithinClick(_ p: Point<DocumentSpace>, of start: Point<DocumentSpace>) -> Bool {
        let a = viewport.viewPoint(p), b = viewport.viewPoint(start)
        return hypot(a.x - b.x, a.y - b.y) < Self.clickSlop
    }

    /// A pointer gesture is in progress; the viewport stays put so a stationary press stays a click.
    public var isPointerGestureActive: Bool {
        if case .idle = gesture { return false }
        return true
    }

    /// An area that will hide pixels is being drawn; the document does not have it yet.
    var isDrawingCover: Bool {
        guard case .create(let tool, _, _) = gesture, case .region(_, let rect) = draft else { return false }
        return [.redact, .blur, .pixelate, .erase].contains(tool) && areaToCover(rect) != nil
    }

    /// The part of the canvas that an area effect drawn as `rect` applies to; nil for a click.
    private func areaToCover(_ rect: Rect<DocumentSpace>) -> Rect<DocumentSpace>? {
        isClick(rect) ? nil : rect.intersection(document.canvasRect)
    }

    private func isClick(_ rect: Rect<DocumentSpace>) -> Bool {
        let slop = viewport.documentLength(Self.clickSlop)
        return rect.width < slop && rect.height < slop
    }

    /// Commits the progress so far and retires this drag before an independent edit can land.
    func settleTransformGesture() {
        switch gesture {
        case .move, .resize:
            gesture = .idle
            draft = nil
            snapGuides = []
            if continuousChangeID == nil {
                session.endGroup()
                releaseUnreachableAssets()
                noteUndoEvictionIfNeeded()
            }
        case .idle, .create, .marquee, .ruler, .sample:
            break
        }
    }

    private func combinedFrame(of items: [EditorItemID], in document: Document) -> Rect<DocumentSpace>? {
        let frames = items.compactMap { EditorGeometry.frame(of: $0, in: document) }
        guard let first = frames.first else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    private func siblingFrames(excluding excluded: Set<EditorItemID>, in document: Document) -> [Rect<DocumentSpace>] {
        var result: [Rect<DocumentSpace>] = []
        for layer in document.layers where !excluded.contains(.layer(layer.id)) {
            if let f = EditorGeometry.frame(of: layer, in: document) { result.append(f) }
        }
        for ann in document.annotations where !excluded.contains(.annotation(ann.id)) {
            if let f = EditorGeometry.frame(of: ann) { result.append(f) }
        }
        for mask in document.masks where !excluded.contains(.mask(mask.id)) {
            result.append(mask.outputRect)
        }
        for obf in document.obfuscations where !excluded.contains(.obfuscation(obf.id)) {
            result.append(obf.rect)
        }
        for callout in document.callouts where !excluded.contains(.callout(callout.id)) {
            result.append(EditorGeometry.frame(of: callout))
        }
        return result
    }

    /// Hover (no button): drives the loupe.
    public func pointerMoved(to p: Point<DocumentSpace>) {
        guard !isClosed, p.isFinite, tool == .loupe, case .idle = gesture else { return }
        inspect(at: p)
    }

    /// Abandons the current gesture: creation drafts vanish, and a move or resize is undone.
    public func cancelGesture() {
        let current = gesture
        gesture = .idle
        draft = nil
        snapGuides = []
        switch current {
        case .move, .resize:
            guard continuousChangeID == nil else { return }
            let before = session.document, epoch = session.privacyEpoch
            session.cancelGroup()
            noteUndoEvictionIfNeeded()
            didChange(from: before, epoch: epoch)
        default:
            break
        }
    }

    // MARK: Select tool

    private func beginSelectGesture(at p: Point<DocumentSpace>, modifiers: EditorModifiers) {
        if let (handle, point) = handle(at: p), let item = selection.first, let frame = frame(of: item) {
            gesture = .resize(item: item, handle: handle, frame: frame, original: document, start: p, anchor: point)
            return
        }
        if let hit = item(at: p) {
            // A mask's tolerance band selects it; only its body or a handle square may move it.
            if case .mask(let id) = hit, let mask = document.masks.first(where: { $0.id == id }),
                !EditorGeometry.containsInclusive(mask.outputRect, p)
            {
                select(hit, extending: modifiers.contains(.shift))
                return
            }
            if modifiers.contains(.shift) {
                select(hit, extending: true)
                guard selection.contains(hit) else { return }
            } else if !selection.contains(hit) {
                selection = [hit]
                loadSelectedTextAppearance()
            }
            gesture = .move(items: orderedSelection, start: p, original: document)
            return
        }
        let initial = modifiers.contains(.shift) ? selection : []
        selection = initial
        gesture = .marquee(start: p, initial: initial)
    }

    private func replaceDocumentInGesture(_ label: String, with updated: Document) {
        guard !showsOutputPreview, updated != document else { return }
        endContinuousChange()
        session.beginGroup(label)
        let before = session.document, epoch = session.privacyEpoch
        do {
            try session.perform(label) { $0 = updated }
        } catch {
            return
        }
        didChange(from: before, epoch: epoch)
    }

    private func resize(
        _ document: inout Document, item: EditorItemID, handle: EditorHandle, frame: Rect<DocumentSpace>,
        to p: Point<DocumentSpace>, modifiers: EditorModifiers
    ) throws {
        if try resizeEndpointIfApplicable(&document, item: item, handle: handle, to: p) {
            return
        }
        let keepAspect = keepsAspectRatioOnResize(item, in: document, modifiers: modifiers)
        let rect = EditorGeometry.resize(
            frame, handle: handle, to: p, keepAspect: keepAspect, minimum: viewport.documentLength(4))
        try Self.setFrame(&document, item: item, to: rect)
    }

    private func resizeEndpointIfApplicable(
        _ document: inout Document, item: EditorItemID, handle: EditorHandle, to p: Point<DocumentSpace>
    ) throws -> Bool {
        guard case .annotation(let id) = item, handle == .start || handle == .end || handle == .bend,
            let index = document.annotations.firstIndex(where: { $0.id == id })
        else { return false }
        switch document.annotations[index].kind {
        case .arrow:
            try resizeArrow(&document.annotations[index], handle: handle, to: p)
            return true
        case .line(let start, let end):
            document.annotations[index].kind =
                handle == .start ? .line(start: p, end: end) : .line(start: start, end: p)
            return true
        default:
            return false
        }
    }

    private func resizeArrow(_ annotation: inout Annotation, handle: EditorHandle, to p: Point<DocumentSpace>) throws {
        guard case .arrow(let start, let end, let control, let head) = annotation.kind else { return }
        var changed = annotation
        if handle == .bend {
            guard control != nil else { return }
            changed.kind = .arrow(
                start: start, end: end, control: ArrowCurve.control(start: start, end: end, bend: p), head: head)
        } else {
            let original = handle == .start ? start : end
            let movedControl = control?.offset(dx: p.x / 2 - original.x / 2, dy: p.y / 2 - original.y / 2)
            changed.kind =
                handle == .start
                ? .arrow(start: p, end: end, control: movedControl, head: head)
                : .arrow(start: start, end: p, control: movedControl, head: head)
        }
        try Self.validateArrow(changed)
        annotation = changed
    }

    private func keepsAspectRatioOnResize(
        _ item: EditorItemID, in document: Document, modifiers: EditorModifiers
    ) -> Bool {
        if modifiers.contains(.shift) { return true }
        switch item {
        case .layer: return true
        case .annotation(let id):
            guard let annotation = document.annotations.first(where: { $0.id == id }), case .text = annotation.kind
            else { return false }
            return true
        default: return false
        }
    }

    // MARK: Creation

    private func updateDraft(
        tool: EditorTool, start: Point<DocumentSpace>, points: [Point<DocumentSpace>], current: Point<DocumentSpace>,
        modifiers: EditorModifiers
    ) {
        switch tool {
        case .arrow:
            draft = .annotation(
                Annotation(
                    kind: arrowKind(
                        from: start, to: Self.constrainedEnd(start, current, modifiers),
                        points: points, modifiers: modifiers),
                    style: style.annotationStyle))
        case .line:
            draft = .annotation(
                Annotation(
                    kind: .line(start: start, end: Self.constrainedEnd(start, current, modifiers)),
                    style: style.annotationStyle))
        case .rectangle:
            draft = .annotation(
                Annotation(
                    kind: .rectangle(
                        EditorGeometry.constrainedRect(from: start, to: current, square: modifiers.contains(.shift))),
                    style: style.annotationStyle))
        case .ellipse:
            draft = .annotation(
                Annotation(
                    kind: .ellipse(
                        EditorGeometry.constrainedRect(from: start, to: current, square: modifiers.contains(.shift))),
                    style: style.annotationStyle))
        case .freehand:
            draft = .annotation(Annotation(kind: .freehand(points, smoothed: nil), style: style.annotationStyle))
        case .highlighter:
            draft = .annotation(Annotation(kind: .highlighter(points, smoothed: nil), style: style.highlighterStyle))
        case .crop:
            draft = .region(tool, cropRect(from: start, to: current, modifiers: modifiers))
        case .redact, .blur, .pixelate, .erase, .spotlight, .magnifier:
            draft = .region(
                tool, EditorGeometry.constrainedRect(from: start, to: current, square: modifiers.contains(.shift)))
        default:
            draft = nil
        }
    }

    static func constrainedEnd(_ start: Point<DocumentSpace>, _ end: Point<DocumentSpace>, _ modifiers: EditorModifiers)
        -> Point<DocumentSpace>
    {
        guard modifiers.contains(.shift) else { return end }
        let dx = end.x - start.x, dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return end }
        let step = Double.pi / 4
        let angle = (atan2(dy, dx) / step).rounded() * step
        return Point(x: start.x + cos(angle) * length, y: start.y + sin(angle) * length)
    }

    private func commitCreation(
        tool: EditorTool, start: Point<DocumentSpace>, points: [Point<DocumentSpace>], end: Point<DocumentSpace>,
        modifiers: EditorModifiers
    ) {
        let slop = viewport.documentLength(Self.clickSlop)
        let square = modifiers.contains(.shift)
        let rect = EditorGeometry.constrainedRect(from: start, to: end, square: square)
        let isClick = isClick(rect)
        let created: EditorItemID?
        switch tool {
        case .arrow, .line:
            created = commitLineOrArrow(
                tool: tool, start: start, end: end, points: points, modifiers: modifiers, slop: slop)
        case .rectangle, .ellipse:
            created = commitShape(tool: tool, rect: rect, isClick: isClick)
        case .freehand, .highlighter:
            created = commitStroke(tool: tool, points: points)
        case .crop:
            let crop = cropRect(from: start, to: end, modifiers: modifiers)
            if !isClick, !crop.isEmpty { setCrop(crop) }
            return
        case .redact, .blur, .pixelate, .erase, .spotlight, .magnifier:
            created = commitAreaEffect(tool: tool, rect: rect)
        default:
            return
        }
        if let created { selection = [created] }
    }

    private func commitLineOrArrow(
        tool: EditorTool, start: Point<DocumentSpace>, end: Point<DocumentSpace>,
        points: [Point<DocumentSpace>], modifiers: EditorModifiers, slop: Double
    ) -> EditorItemID? {
        let tip = Self.constrainedEnd(start, end, modifiers)
        guard hypot(tip.x - start.x, tip.y - start.y) >= slop else { return nil }
        let segment = Annotation(
            kind: tool == .arrow
                ? arrowKind(from: start, to: tip, points: points, modifiers: modifiers)
                : .line(start: start, end: tip),
            style: style.annotationStyle)
        do { try Self.validateArrow(segment) } catch {
            post(.arrowGeometryRefused)
            return nil
        }
        endContinuousChange()
        guard edit(tool == .arrow ? "Arrow" : "Line", { $0.annotations.append(segment) }) else { return nil }
        return .annotation(segment.id)
    }

    private func commitShape(tool: EditorTool, rect: Rect<DocumentSpace>, isClick: Bool) -> EditorItemID? {
        guard !isClick else { return nil }
        let shape = Annotation(
            kind: tool == .rectangle ? .rectangle(rect) : .ellipse(rect), style: style.annotationStyle)
        guard edit(tool == .rectangle ? "Rectangle" : "Ellipse", { $0.annotations.append(shape) }) else { return nil }
        return .annotation(shape.id)
    }

    private func commitStroke(tool: EditorTool, points: [Point<DocumentSpace>]) -> EditorItemID? {
        guard points.count >= 2 else { return nil }
        // Smoothing happens once, here; the stored points are what the canvas and export draw.
        let smoothed: Bool? = style.smoothsStrokes ? true : nil
        let kept =
            style.smoothsStrokes ? StrokeSmoothing.simplify(points, tolerance: StrokeSmoothing.tolerance) : points
        let stroke =
            tool == .freehand
            ? Annotation(kind: .freehand(kept, smoothed: smoothed), style: style.annotationStyle)
            : Annotation(kind: .highlighter(kept, smoothed: smoothed), style: style.highlighterStyle)
        if tool == .highlighter, style.snapsHighlighterToText, let strokeBounds = Rect.bounding(points),
            let padded = strokeBounds.insetBy(
                dx: -style.highlighterStyle.lineWidth / 2, dy: -style.highlighterStyle.lineWidth / 2
            )
            .intersection(document.canvasRect),
            !padded.isEmpty
        {
            return addTextSnappedHighlight(covering: padded, fallback: stroke)
        }
        guard edit(tool == .freehand ? "Draw" : "Highlight", { $0.annotations.append(stroke) }) else { return nil }
        return .annotation(stroke.id)
    }

    private func commitAreaEffect(tool: EditorTool, rect: Rect<DocumentSpace>) -> EditorItemID? {
        guard let area = areaToCover(rect) else { return nil }
        switch tool {
        case .redact:
            return redactsTextOnly ? addTextRedaction(covering: area) : addRedaction(covering: area)
        case .blur, .pixelate, .erase:
            let (effectStyle, label): (CosmeticObfuscation.Style, String) =
                switch tool {
                case .blur: (.blur(radius: Self.defaultBlurRadius), "Blur")
                case .pixelate: (.pixelate(blockSize: Self.defaultPixelBlock), "Pixelate")
                default: (.erase, "Erase")
                }
            let effect = CosmeticObfuscation(rect: area, style: effectStyle)
            return edit(label, { $0.obfuscations.append(effect) }) ? .obfuscation(effect.id) : nil
        case .spotlight:
            let callout = Callout(kind: .spotlight(area, dimOpacity: Self.defaultSpotlightDim))
            return edit("Spotlight", { $0.callouts.append(callout) }) ? .callout(callout.id) : nil
        case .magnifier:
            let callout = Callout(kind: .magnifier(source: area, destination: magnifierDestination(for: area)))
            return edit("Magnifier", { $0.callouts.append(callout) }) ? .callout(callout.id) : nil
        default:
            return nil
        }
    }

    private func arrowKind(
        from start: Point<DocumentSpace>, to end: Point<DocumentSpace>,
        points: [Point<DocumentSpace>] = [], modifiers: EditorModifiers = []
    ) -> Annotation.Kind {
        let head = style.arrowHead == .filled ? nil : style.arrowHead
        let control: Point<DocumentSpace>?
        if modifiers.contains(.shift) {
            control = style.curvedArrows ? ArrowCurve.defaultControl(start: start, end: end) : nil
        } else {
            var trail = points
            if trail.isEmpty {
                trail = [start, end]
            } else if trail.last != end {
                trail.append(end)
            }
            if let fitted = ArrowFit.control(for: trail),
                (try? Self.validateArrow(
                    Annotation(
                        kind: .arrow(start: start, end: end, control: fitted, head: head), style: style.annotationStyle)
                )) != nil
            {
                control = fitted
            } else {
                control = style.curvedArrows ? ArrowCurve.defaultControl(start: start, end: end) : nil
            }
        }
        return .arrow(start: start, end: end, control: control, head: head)
    }

    static let defaultBlurRadius = 12.0
    static let defaultPixelBlock = 12.0
    static let defaultSpotlightDim = 0.55
    public static let magnification = 2.0

    /// Adds a secure, opaque redaction bound to the covered source pixels (FR-06).
    @discardableResult
    func addRedaction(covering rect: Rect<DocumentSpace>) -> EditorItemID? {
        let snapped = EditorGeometry.outwardIntegral(rect)
        guard !isClosed, let area = snapped.intersection(document.canvasRect) else { return nil }
        let fill = redactionFill
        let id = MaskID()
        // Through the one edit path, so the preview guard and coverage rule apply (R5-03).
        let ok = edit("Redact") { document in
            guard fill.isOpaque else { throw DocumentError.translucentSecureMask }
            do { try area.validated() } catch { throw DocumentError.invalidGeometry }
            guard !area.isEmpty else { throw DocumentError.emptyMask }
            document.masks.append(
                SecureMask(id: id, outputRect: area, sourceRegions: try document.sourceRegions(for: area), fill: fill))
        }
        return ok ? .mask(id) : nil
    }

    /// A magnified copy of `source` next to it, kept inside the canvas where possible.
    func magnifierDestination(for source: Rect<DocumentSpace>) -> Rect<DocumentSpace> {
        let canvas = document.canvasRect
        let width = min(source.width * Self.magnification, canvas.width)
        let height = min(source.height * Self.magnification, canvas.height)
        var x = source.maxX + 16
        if x + width > canvas.maxX { x = source.minX - 16 - width }
        x = min(max(x, canvas.minX), max(canvas.minX, canvas.maxX - width))
        let y = min(max(source.midY - height / 2, canvas.minY), max(canvas.minY, canvas.maxY - height))
        return Rect(x: x, y: y, width: width, height: height)
    }

    // MARK: Text

    /// Starts editing an existing text annotation (double-click, Return on a selected text).
    public func beginEditingText(_ id: AnnotationID) {
        guard !isClosed, admitsAction(), !showsOutputPreview else { return }
        // First: an unfinished move or resize is undone, and the text is where it was before.
        cancelGesture()
        guard let annotation = document.annotations.first(where: { $0.id == id }),
            case .text(let text) = annotation.kind
        else { return }
        selection = [.annotation(id)]
        loadSelectedTextAppearance()
        textEditing = EditorTextEditing(
            annotationID: id, origin: text.origin, initialString: text.string, fontSize: text.fontSize,
            annotationStyle: annotation.style, maxWidth: text.maxWidth, appearance: text.resolvedAppearance)
    }

    /// Starts typing an attached text note beside a single selected arrow, line, rectangle, or
    /// ellipse (Draw-then-Type). Returns true when text input opens.
    @discardableResult
    public func beginNoteForSelection() -> Bool {
        guard !isClosed, admitsAction(), !showsOutputPreview, textEditing == nil,
            selection.count == 1, let item = selection.first, case .annotation(let id) = item,
            let annotation = document.annotations.first(where: { $0.id == id }),
            Self.supportsAttachedNote(annotation.kind)
        else { return false }
        // First: an unfinished move or resize is undone, and the note goes beside the shape that stays.
        cancelGesture()
        guard let anchorFrame = frame(of: item) else { return false }
        let origin = NotePlacement.origin(beside: anchorFrame, in: document.canvasRect, fontSize: style.fontSize)
        textEditing = EditorTextEditing(
            annotationID: nil, origin: origin, initialString: "", fontSize: style.fontSize,
            annotationStyle: style.textAnnotationStyle, maxWidth: nil, appearance: style.textAppearance)
        return true
    }

    private static func supportsAttachedNote(_ kind: Annotation.Kind) -> Bool {
        switch kind {
        case .arrow, .line, .rectangle, .ellipse: true
        case .text, .freehand, .highlighter, .step: false
        }
    }

    /// Ends text editing with the text view's final string: one undo step. An empty new text adds
    /// nothing; emptying an existing text deletes it.
    public func commitTextEditing(_ string: String) {
        guard let editing = textEditing else { return }
        textEditing = nil
        let isBlank = string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard editing.annotationID != nil || !isBlank else { return }
        endContinuousChange()
        if let id = editing.annotationID {
            if isBlank {
                edit("Delete Text") { $0.annotations.removeAll { $0.id == id } }
                return
            }
            edit("Edit Text") { document in
                guard let index = document.annotations.firstIndex(where: { $0.id == id }),
                    case .text(var text) = document.annotations[index].kind
                else { return }
                text.string = string
                document.annotations[index].kind = .text(text)
            }
            return
        }
        let text = Annotation(
            kind: .text(
                Annotation.TextContent(
                    origin: editing.origin, string: string, fontSize: editing.fontSize, maxWidth: editing.maxWidth,
                    appearance: editing.appearance)),
            style: editing.annotationStyle)
        if edit("Text", { $0.annotations.append(text) }) { selection = [.annotation(text.id)] }
    }

    public func cancelTextEditing() { textEditing = nil }

    // MARK: Viewport

    /// Called by the canvas on layout; the first call fits the document. `bottomInset` is the
    /// height that floating chrome covers at the bottom of the canvas.
    public func setViewportSize(_ size: Size<ViewSpace>, backingScale: Double, bottomInset: Double = 0) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        viewportSize = size
        fitBottomInset = EditorViewport.clampedBottomInset(bottomInset, forHeight: size.height)
        if backingScale.isFinite, backingScale > 0 { self.backingScale = backingScale }
        if !hasFittedViewport {
            hasFittedViewport = true
            zoomToFit()
        }
    }

    /// A mouse wheel zooms around `anchor` when Settings turns wheel zoom on (Option scrolls);
    /// any scroll zooms with Command; otherwise it scrolls. Trackpad and momentum scrolling never
    /// wheel-zoom. A notched wheel's line counts as ten points.
    public func scrollWheel(_ wheel: EditorScrollWheel, at anchor: Point<ViewSpace>) {
        guard wheel.deltaX.isFinite, wheel.deltaY.isFinite else { return }
        let preferences = environment.settings.preferences
        let points = wheel.isPrecise ? 1.0 : 10.0
        let zooms = preferences.zoomsWithScrollWheel && wheel.isMouseWheel ? !wheel.option : wheel.command
        guard zooms else { return pan(dx: wheel.deltaX * points, dy: wheel.deltaY * points) }
        guard anchor.isFinite else { return }
        let direction = preferences.zoomsWithScrollWheel && preferences.reversesScrollWheelZoom ? -1.0 : 1.0
        setZoom(viewport.zoom * exp(direction * wheel.deltaY * points * 0.01), anchor: anchor)
    }

    public func setViewport(_ viewport: EditorViewport) {
        guard !isPointerGestureActive else { return }
        self.viewport = viewport
    }

    /// Zoom where 100 % shows one document pixel per device pixel.
    public var zoomPercent: Double { viewport.zoom * backingScale * 100 }

    /// The part of the canvas that floating chrome does not cover (its top-left is the canvas's).
    var visibleViewportSize: Size<ViewSpace> {
        Size(width: viewportSize.width, height: max(1, viewportSize.height - fitBottomInset))
    }

    public func zoomToFit() {
        guard viewportSize.width > 0, !isPointerGestureActive else { return }
        viewport = .fitting(shownRect, in: viewportSize, bottomInset: fitBottomInset, maxZoom: 1 / backingScale)
    }

    /// What the canvas shows: the image being edited, or in Output Preview the whole framed output.
    public var shownRect: Rect<DocumentSpace> {
        showsOutputPreview ? document.framedRect(exportScale: currentOutputKey.scale) : document.canvasRect
    }

    public func zoomToActualPixels() {
        guard viewportSize.width > 0, !isPointerGestureActive else { return }
        viewport = .centered(on: document.contentRect, in: visibleViewportSize, zoom: 1 / backingScale)
    }

    public func zoomIn(anchor: Point<ViewSpace>? = nil) { setZoom(viewport.nextZoomIn(), anchor: anchor) }

    public func zoomOut(anchor: Point<ViewSpace>? = nil) { setZoom(viewport.nextZoomOut(), anchor: anchor) }

    public func setZoom(_ zoom: Double, anchor: Point<ViewSpace>? = nil) {
        guard !isPointerGestureActive else { return }
        let center = anchor ?? Point(x: viewportSize.width / 2, y: visibleViewportSize.height / 2)
        viewport.setZoom(zoom, anchor: center)
    }

    public func zoomToSelection() {
        let frames = selection.compactMap(frame(of:))
        guard viewportSize.width > 0, !isPointerGestureActive, let first = frames.first else { return }
        let union = frames.dropFirst().reduce(first) { $0.union($1) }
        viewport = .fitting(union, in: viewportSize, margin: 48, bottomInset: fitBottomInset)
    }

    public func pan(dx: Double, dy: Double) {
        guard !isPointerGestureActive else { return }
        viewport.pan(dx: dx, dy: dy)
    }

    static func snapped(_ p: Point<DocumentSpace>) -> Point<DocumentSpace> {
        Point(x: p.x.rounded(), y: p.y.rounded())
    }
}
