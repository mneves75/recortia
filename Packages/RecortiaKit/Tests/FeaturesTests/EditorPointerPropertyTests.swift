import Domain
import Foundation
import Testing

@testable import Features

// Rules every pointer gesture must keep, whatever is on the canvas, at any zoom, and whatever else
// happens before the button is released. They are written from what the person sees (what is drawn
// under the pointer, how far it travelled on screen), not from how the editor finds an object.
@Suite("What a pointer gesture may change")
@MainActor
struct EditorPointerPropertyTests {
    @Test("A gesture changes only what was pressed, only when the pointer moved, in one undo step", arguments: 0..<4)
    func gestures(group: Int) async throws {
        var changed = 0, still = 0, interrupted = 0
        for seed in group * 150..<(group + 1) * 150 {
            var rng = SplitMix64(seed: UInt64(seed))
            let scene = Scene(using: &rng)
            for number in 1...4 {
                let gesture = Gesture(in: scene, using: &rng)
                let broken = gesture.run(in: scene)
                guard broken.isEmpty else {
                    Issue.record("seed \(seed), gesture \(number), \(gesture): \(broken.joined(separator: "; "))")
                    return
                }
                changed += gesture.changedDocument ? 1 : 0
                still += gesture.isStill ? 1 : 0
                interrupted += gesture.wasInterrupted ? 1 : 0
            }
            scene.harness.model.close()
        }
        // The rules say nothing when no gesture changes, waits or is interrupted.
        #expect(changed > 60 && still > 60 && interrupted > 15, "\(changed), \(still), \(interrupted)")
    }
}

/// A document with one of everything that can be drawn, at random places, sizes and zoom.
@MainActor
private final class Scene {
    let harness = EditorHarness()
    var model: EditorModel { harness.model }

    init(using rng: inout SplitMix64) {
        model.setViewportSize(Size(width: 800, height: 600), backingScale: 2)
        func rect() -> Rect<DocumentSpace> {
            Rect(
                x: Double(Int.random(in: -10...340, using: &rng)), y: Double(Int.random(in: -10...240, using: &rng)),
                width: Double(Int.random(in: 6...110, using: &rng)), height: Double(Int.random(in: 6...80, using: &rng))
            )
        }
        func draw(_ tool: EditorTool) {
            let r = rect()
            model.selectTool(tool)
            harness.drag((r.minX, r.minY), (r.maxX, r.maxY), steps: 2)
        }
        let layer = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 90, height: 60), origin: .imported)
        let corner = rect()
        var pasted = ImageLayer(assetID: layer.id)
        pasted.placement.translation = Point(x: corner.minX, y: corner.minY)
        model.edit("Paste") { [pasted] document in
            document.assets[layer.id] = layer
            document.layers.append(pasted)
        }
        let tools: [EditorTool] = [
            .redact, .rectangle, .ellipse, .arrow, .line, .blur, .spotlight, .magnifier, .freehand, .highlighter,
        ]
        draw(.redact)
        if Bool.random(using: &rng) { model.setFillColor(.yellow) }
        for _ in 0..<Int.random(in: 2...6, using: &rng) { draw(tools.randomElement(using: &rng) ?? .redact) }
        if Bool.random(using: &rng) {
            let at = rect()
            model.selectTool(.text)
            harness.click(at.minX, at.minY)
            model.commitTextEditing("Text")
        }
        model.selectTool(.select)
        model.setZoom(exp(Double.random(in: log(0.1)...log(8), using: &rng)))
        model.setShowsOutputPreview(Int.random(in: 0..<8, using: &rng) == 0)
    }
}

/// One press, its movements in view points, what else happens meanwhile, and the release.
@MainActor
private final class Gesture: CustomStringConvertible {
    private enum Meanwhile: CaseIterable {
        case scroll, zoom, fit, otherViewport, undo, redo, escape, preview
    }

    private static let click = EditorModel.clickSlop

    private let tool: EditorTool
    private let selected: Set<EditorItemID>
    private let modifiers: EditorModifiers
    private let press: Point<ViewSpace>
    private let path: [(dx: Double, dy: Double)]
    private let meanwhile: (after: Int, what: Meanwhile)?
    private let increasesContrast: Bool
    /// Half of a drawn handle square and its line, in view points.
    private var handle: Double {
        (EditorModel.handleSquareSide(increasedContrast: increasesContrast)
            + EditorModel.handleLineWidth(increasedContrast: increasesContrast)) / 2
    }
    private(set) var changedDocument = false
    private(set) var wasInterrupted = false
    let isStill: Bool

    nonisolated var description: String {
        MainActor.assumeIsolated {
            "\(tool) at (\(press.x), \(press.y)) by \(path.map { "(\($0.dx), \($0.dy))" }.joined(separator: " "))"
                + (meanwhile.map { ", \($0.what) after \($0.after)" } ?? "") + " with \(selected.count) selected"
        }
    }

    init(in scene: Scene, using rng: inout SplitMix64) {
        let model = scene.model, items = model.allItemIDs
        tool =
            Int.random(in: 0..<10, using: &rng) < 7
            ? .select : EditorTool.allCases.randomElement(using: &rng) ?? .select
        let target = items.randomElement(using: &rng)
        switch Int.random(in: 0..<4, using: &rng) {
        case 0: selected = []
        case 1: selected = Set([target, items.randomElement(using: &rng)].compactMap { $0 })
        default: selected = Set([target].compactMap { $0 })
        }
        modifiers = [[], [], [], [], .shift, .command].randomElement(using: &rng) ?? []
        // Near a corner, an edge or the middle of something: the places where a few points matter.
        let frame = target.flatMap(model.frame(of:)) ?? model.document.canvasRect
        let spot = Point<DocumentSpace>(
            x: [frame.minX, frame.midX, frame.maxX].randomElement(using: &rng) ?? 0,
            y: [frame.minY, frame.midY, frame.maxY].randomElement(using: &rng) ?? 0)
        let near = model.viewport.viewPoint(spot)
        increasesContrast = Bool.random(using: &rng)
        // Every other press is on the rim of a handle, drawn wider with increased contrast.
        let rim = increasesContrast ? 5.9 : 4.4
        let offset =
            Bool.random(using: &rng)
            ? (x: Bool.random(using: &rng) ? rim : -rim, y: Bool.random(using: &rng) ? rim : -rim)
            : (x: Double.random(in: -8...8, using: &rng), y: Double.random(in: -8...8, using: &rng))
        press = Point(x: near.x + offset.x, y: near.y + offset.y)
        let isStill = Int.random(in: 0..<5, using: &rng) < 2
        self.isStill = isStill
        let reach = isStill ? Self.click / 2 - 0.1 : 70
        path = (0..<Int.random(in: isStill ? 0...3 : 1...4, using: &rng)).map { _ in
            (Double.random(in: -reach...reach, using: &rng), Double.random(in: -reach...reach, using: &rng))
        }
        meanwhile =
            Int.random(in: 0..<3, using: &rng) == 0
            ? (Int.random(in: 0...path.count, using: &rng), Meanwhile.allCases.randomElement(using: &rng) ?? .scroll)
            : nil
    }

    /// Runs the gesture and returns the rules it broke.
    func run(in scene: Scene) -> [String] {
        let model = scene.model
        model.selectTool(tool)
        model.setSelection(selected)
        model.handlesDrawnWithIncreasedContrast = increasesContrast
        let before = model.document, inPreview = model.showsOutputPreview
        let pressed = model.viewport.documentPoint(press)
        let mayMove = masksUnder(pressed, in: model)
        let resized = maskWithCornerUnderPointer(in: model)
        let copy = scene.harness.export.beginLibraryCopy(of: before.id)
        defer { scene.harness.export.endLibraryCopy(copy) }

        model.pointerDown(at: pressed, modifiers: modifiers)
        var endedEarly = act(on: model, after: 0)
        for (index, step) in path.enumerated() {
            model.pointerDragged(to: position(step, in: model), modifiers: modifiers)
            endedEarly = act(on: model, after: index + 1) || endedEarly
        }
        model.pointerUp(
            at: path.last.map { position($0, in: model) } ?? position((0, 0), in: model), modifiers: modifiers)
        let isTyping = model.textEditing != nil
        model.cancelTextEditing()

        let after = model.document
        changedDocument = after != before
        wasInterrupted = endedEarly
        var broken: [String] = []
        func rule(_ holds: Bool, _ text: String) { if !holds { broken.append(text) } }
        rule(!model.isPointerGestureActive && model.draft == nil, "the gesture goes on after the release")
        if endedEarly { rule(!changedDocument, "a gesture that was given up changed the document") }
        if inPreview { rule(!changedDocument && !isTyping, "Output Preview let the document change") }
        if isStill, ![.step, .freehand, .highlighter].contains(tool) {
            // Pens and numbered steps leave a mark where they are pressed; nothing else does.
            rule(!changedDocument, "a click changed the document")
            rule(changedDocument || !copy.isRevoked, "a click that changed nothing withdrew the Library copy")
        }
        if changedDocument { rule(copy.isRevoked, "the Library copy of the old document was still allowed") }
        for mask in before.masks where tool == .select {
            let now = after.masks.first { $0.id == mask.id }?.outputRect
            rule(now == mask.outputRect || mayMove.contains(mask.id), "a mask moved that was not pressed")
        }
        if let resized, meanwhile == nil, modifiers.isEmpty, tool == .select, let end = path.last,
            abs(end.dx) > 15, abs(end.dy) > 15
        {
            let now = after.masks.first { $0.id == resized.id }?.outputRect
            rule(now?.size != resized.outputRect.size, "a drag on a drawn corner did not resize the mask")
        }
        if tool == .select, modifiers.isEmpty, !endedEarly, case .mask(let id)? = model.selection.first,
            model.selection.count == 1, isStill, !selected.contains(.mask(id))
        {
            rule(mayMove.contains(id) || !imageIsUnder(pressed, in: before), "a click on the image selected a mask")
        }
        if changedDocument, !inPreview {
            model.setShowsOutputPreview(false)
            model.undo()
            rule(model.document == before, "one Undo did not bring back the document before the gesture")
            model.redo()
            rule(model.document == after, "Redo did not bring back what the gesture did")
        }
        return broken
    }

    /// Does what happens after `index` movements; true when it ends the gesture.
    private func act(on model: EditorModel, after index: Int) -> Bool {
        guard let meanwhile, meanwhile.after == index else { return false }
        let isActive = model.isPointerGestureActive
        switch meanwhile.what {
        case .scroll:
            model.scrollWheel(EditorScrollWheel(deltaX: 9, deltaY: 14, isPrecise: true, isMouseWheel: false), at: press)
        case .zoom: model.zoomIn(anchor: press)
        case .fit: model.zoomToFit()
        case .otherViewport:
            var other = model.viewport
            other.pan(dx: 11, dy: -6)
            model.setViewport(other)
        // With no gesture to give up these act on the document or the view, which is not a gesture.
        case .undo where isActive: model.undo()
        case .redo where isActive: model.redo()
        case .escape where isActive: model.cancelGesture()
        case .preview where isActive: model.setShowsOutputPreview(true)
        case .undo, .redo, .escape, .preview: return false
        }
        return isActive && [.undo, .redo, .escape, .preview].contains(meanwhile.what)
    }

    private func position(_ step: (dx: Double, dy: Double), in model: EditorModel) -> Point<DocumentSpace> {
        model.viewport.documentPoint(Point(x: press.x + step.dx, y: press.y + step.dy))
    }

    /// The masks drawn under the pointer: their box, the handles of the only selected one, and those
    /// that are (or with Shift become) selected together with something else and so move with it.
    private func masksUnder(_ p: Point<DocumentSpace>, in model: EditorModel) -> Set<MaskID> {
        let selection = model.selection
        return Set(
            model.document.masks.filter { mask in
                let box = mask.outputRect
                if p.x >= box.minX, p.x <= box.maxX, p.y >= box.minY, p.y <= box.maxY { return true }
                guard selection.contains(.mask(mask.id)) else { return false }
                if selection.count > 1 || modifiers.contains(.shift) { return true }
                return [box.minX, box.midX, box.maxX].contains { x in
                    [box.minY, box.midY, box.maxY].contains { isPressed(x, $0, in: model) }
                }
            }.map(\.id))
    }

    /// Whether the pointer is on the handle drawn at this point of the document.
    private func isPressed(_ x: Double, _ y: Double, in model: EditorModel) -> Bool {
        let drawn = model.viewport.viewPoint(Point(x: x, y: y))
        return abs(drawn.x - press.x) <= handle && abs(drawn.y - press.y) <= handle
    }

    private func maskWithCornerUnderPointer(in model: EditorModel) -> SecureMask? {
        guard !model.showsOutputPreview, model.selection.count == 1, let item = model.selection.first,
            case .mask(let id) = item
        else { return nil }
        return model.document.masks.first { mask in
            let box = mask.outputRect
            return mask.id == id
                && [box.minX, box.maxX].contains { x in [box.minY, box.maxY].contains { isPressed(x, $0, in: model) } }
        }
    }

    private func imageIsUnder(_ p: Point<DocumentSpace>, in document: Document) -> Bool {
        document.layers.contains { layer in
            guard let size = document.assets[layer.assetID]?.pixelSize else { return false }
            let drawn = layer.documentBounds(assetSize: size)
            return p.x >= drawn.minX && p.x <= drawn.maxX && p.y >= drawn.minY && p.y <= drawn.maxY
        }
    }
}
