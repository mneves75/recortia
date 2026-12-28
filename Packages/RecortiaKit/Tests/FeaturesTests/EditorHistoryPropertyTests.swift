import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Features

// What Undo and the selection must be after every editor command, whichever it is. The commands are
// the ones of the mask suite, so a command added there is held to these rules as well.
@Suite("Every command is one undo step, and what it adds is selected")
@MainActor
struct EditorHistoryPropertyTests {
    @Test("Undo and Redo of a command restore the document exactly", arguments: 0..<4)
    func commands(group: Int) async throws {
        var changed = 0, added = 0
        for seed in group * 30..<(group + 1) * 30 {
            var rng = SplitMix64(seed: UInt64(seed) &+ 0xD0C5)
            let fixture = try await Self.scene()
            let model = fixture.harness.model
            for number in 1...16 {
                let step = EditorStep.random(using: &rng)
                let before = model.document, count = model.session.undoCount, items = Set(model.allItemIDs)
                await step.apply(to: fixture, green: 0)
                let after = model.document, now = model.session.undoCount,
                    new = Set(model.allItemIDs).subtracting(items)
                var broken = Self.brokenOffers(model.session)
                if !model.selection.isSubset(of: model.allItemIDs) {
                    broken.append("something that is gone is selected")
                }
                if Set(model.allItemIDs).count != model.allItemIDs.count { broken.append("two objects share one ID") }
                if let edits = step.edits {
                    if before == after, now != count {
                        broken.append("nothing changed, but Undo has \(now - count) more")
                    }
                    if before != after, !(1...edits).contains(now - count) {
                        broken.append("\(now - count) undo steps instead of at most \(edits)")
                    }
                    if !new.isEmpty, !new.isSubset(of: model.selection) {
                        broken.append("the new object is not selected")
                    }
                    if before != after, broken.isEmpty {
                        for _ in count..<now { model.undo() }
                        if model.document != before { broken.append("Undo does not restore the document") }
                        for _ in count..<now { model.redo() }
                        if model.document != after { broken.append("Redo does not repeat the change") }
                        changed += 1
                    }
                    added += new.isEmpty ? 0 : 1
                }
                guard broken.isEmpty else {
                    Issue.record("seed \(seed), step \(number), \(step): \(broken.joined(separator: "; "))")
                    return
                }
            }
            model.close()
        }
        // The rules say nothing when few commands change or add something.
        #expect(changed > 100 && added > 20, "\(changed), \(added)")
    }

    /// A slider or a color well can stay open while the person looks around or begins to type. What
    /// they do meanwhile is not an edit, so the adjustment stays one undo step.
    @Test("An open adjustment is one undo step, whatever else happens that changes nothing", arguments: 0..<100)
    func adjustments(seed: Int) async throws {
        var rng = SplitMix64(seed: UInt64(seed) &+ 0xAD15)
        let drawn = EditorHarness()
        drawn.model.selectTool(.rectangle)
        drawn.drag((40, 40), (120, 100))
        let h = EditorHarness(session: DocumentSession(document: drawn.model.document)), model = h.model
        defer { model.close() }
        model.selectAll()
        let shape = model.selection
        if seed.isMultiple(of: 2) {
            // Something to redo, until the adjustment changes the document.
            model.setLineWidth(9)
            model.undo()
        }
        let before = model.document, count = model.session.undoCount
        var width = 11.0
        let id = model.beginContinuousChange()
        #expect(Self.brokenOffers(model.session) == [])
        model.setLineWidth(width)
        #expect(Self.brokenOffers(model.session) == [])
        var done: [Meanwhile] = []
        for _ in 0..<Int.random(in: 1...4, using: &rng) {
            let what = Meanwhile.allCases.randomElement(using: &rng) ?? .pan
            done.append(what)
            let document = model.document
            what.apply(to: h)
            #expect(model.document == document, "\(what) is not supposed to edit")
            model.setSelection(shape)
            width += 1
            model.setLineWidth(width)
        }
        model.endContinuousChange(id)
        #expect(model.session.undoCount == count + 1, "\(done)")
        model.undo()
        #expect(model.document == before, "\(done)")
    }

    /// Undo and Redo are offered when they change the document, also while an adjustment is open.
    private static func brokenOffers(_ session: DocumentSession) -> [String] {
        var (undone, redone) = (session, session)
        undone.undo()
        redone.redo()
        return [
            session.canUndo == (undone.document != session.document) ? nil : "Undo is offered: \(session.canUndo)",
            session.canRedo == (redone.document != session.document) ? nil : "Redo is offered: \(session.canRedo)",
        ].compactMap { $0 }
    }

    private enum Meanwhile: CaseIterable {
        case pan, zoom, fit, startTyping, clickObject, clickNothing, otherTool, hover, preview, escape

        @MainActor
        func apply(to h: EditorHarness) {
            let model = h.model
            switch self {
            case .pan: model.pan(dx: 12, dy: -7)
            case .zoom: model.setZoom(1.7)
            case .fit: model.zoomToFit()
            case .startTyping:
                model.selectTool(.text)
                h.click(200, 150)
                model.cancelTextEditing()
            case .clickObject, .clickNothing:
                model.selectTool(.select)
                if self == .clickObject { h.click(40, 60) } else { h.click(230, 170) }
            case .otherTool: model.selectTool(.ellipse)
            case .hover: model.pointerMoved(to: Point(x: 60, y: 60))
            case .preview:
                model.setShowsOutputPreview(true)
                model.setShowsOutputPreview(false)
            case .escape: model.cancelGesture()
            }
        }
    }

    /// Two images, a mask, a shape and a text, with no history before them.
    private static func scene() async throws -> SecretExport {
        let secret = FixtureRect(x: 30, y: 30, width: 10, height: 10)
        let fixture = try await SecretExport(width: 200, height: 150, secrets: [secret])
        let h = fixture.harness
        h.model.selectTool(.redact)
        h.drag((30, 30), (40, 40))
        try await fixture.addLayer(width: 100, height: 75, secrets: [], green: 0)
        await EditorStep.addRectangle(x: 60, y: 60, width: 40, height: 30).apply(to: fixture, green: 0)
        await EditorStep.addText(x: 20, y: 100, text: "Text").apply(to: fixture, green: 0)
        let ready = fixture.withoutHistory()
        ready.recognizesRed()
        return ready
    }
}

extension EditorStep {
    /// How many commands this step gives; nil for one that is not an edit of its own.
    fileprivate var edits: Int? {
        switch self {
        case .undo, .redo, .togglePreview, .zoomPan: nil
        // Drawing a rectangle first gives the selected shape its fill color.
        case .restyle, .importAndTransform, .addRectangle: 2
        default: 1
        }
    }
}
