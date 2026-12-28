import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Features

/// An export has no preview of its own: the canvas is the only thing the person checks before an image
/// leaves the Mac. So whatever happened in the editor before, a written image is the one the canvas shows,
/// and when the canvas cannot show it, nothing is written.
@Suite("What leaves the editor is what the canvas shows")
@MainActor
struct EditorOutputPropertyTests {
    private enum Step: CaseIterable {
        case annotate, frame, crop, cover, startCover, togglePreview, breakRenderer, mendRenderer, breakCanvas, undo
        case redo, scale
    }

    /// How often the rules had something to say.
    private struct Seen {
        var previews = 0, canvases = 0, covers = 0, refusals = 0
    }

    @Test("A written image is the one on the canvas, or nothing is written", arguments: 0..<4)
    func writtenImagesAreOnTheCanvas(group: UInt64) async throws {
        var seen = Seen()
        for seed in group * 25..<(group + 1) * 25 {
            var random = SplitMix64(seed: seed)
            let decoder = try RandomDecoder(seed: seed, typesIn: "Packages/RecortiaKit/Sources/Domain")
            let editor = try await SecretExport(
                width: 60, height: 44, secrets: [FixtureRect(x: 20, y: 14, width: 12, height: 10)])
            editor.rendersForReal()
            defer { editor.harness.model.close() }
            var steps: [Step] = []
            // The canvas draws the editing view itself: what it could not draw stays missing until it draws again.
            var undrawn: Document?
            for _ in 0..<7 {
                let step = Step.allCases.randomElement(using: &random) ?? .undo
                steps.append(step)
                let copy = editor.harness.export.beginLibraryCopy(of: editor.harness.model.document.id)
                defer { editor.harness.export.endLibraryCopy(copy) }
                take(step, in: editor.harness, decoder)
                if step == .breakCanvas { undrawn = editor.harness.model.document }
                if undrawn != nil, undrawn != editor.harness.model.document {
                    editor.harness.model.reportCanvasDrawSucceeded()
                    undrawn = nil
                }
                if Int.random(in: 0..<4, using: &random) > 0 { await editor.harness.settle() }
                let broken = try await export(
                    from: editor, &seen, copyWasRevoked: copy.isRevoked, canvasIsEmpty: undrawn != nil)
                editor.harness.model.cancelGesture()
                guard let broken else { continue }
                Issue.record("seed \(seed), \(steps): \(broken)")
                return
            }
        }
        #expect(
            seen.previews > 4 && seen.canvases > 20 && seen.covers > 4 && seen.refusals > 4, "hardly tested: \(seen)")
    }

    private func take(_ step: Step, in harness: EditorHarness, _ decoder: RandomDecoder) {
        let model = harness.model
        switch step {
        case .annotate:
            guard let annotation = try? decoder.next(Annotation.self) else { return }
            model.edit("Annotate") { document in
                document.annotations.append(annotation)
                // The secret is red, and red ink would look like it.
                document.annotations[document.annotations.count - 1].style.stroke = .black
                document.annotations[document.annotations.count - 1].style.fill = nil
            }
        case .frame:
            guard let padding = try? decoder.next(Presentation.self).padding, padding >= 0 else { return }
            model.edit("Frame") { $0.presentation = Presentation(background: .solid(.black), padding: padding) }
        case .crop:
            model.edit("Crop") { $0.crop = $0.crop == nil ? Rect(x: 4, y: 3, width: 50, height: 36) : nil }
        case .cover, .startCover:
            model.setShowsOutputPreview(false)
            model.selectTool(.redact)
            model.pointerDown(at: Point(x: 16, y: 10), modifiers: [])
            model.pointerDragged(to: Point(x: 38, y: 30), modifiers: [])
            if step == .cover { model.pointerUp(at: Point(x: 38, y: 30), modifiers: []) }
        case .togglePreview: model.setShowsOutputPreview(!model.showsOutputPreview)
        case .breakRenderer: harness.renderer.fails = true
        case .mendRenderer: harness.renderer.fails = false
        case .breakCanvas: model.reportCanvasRenderFailure()
        case .undo: model.undo()
        case .redo: model.redo()
        case .scale:
            harness.settings.update { $0.defaultExportScale = $0.defaultExportScale == 1 ? 2 : 1 }
            model.scheduleOutputRender()
        }
    }

    /// Copies the image, and compares what was written with what the canvas shows. Returns the broken rule.
    private func export(
        from editor: SecretExport, _ seen: inout Seen, copyWasRevoked: Bool, canvasIsEmpty: Bool
    ) async throws -> String? {
        let harness = editor.harness, model = harness.model
        let isCovering = model.isPointerGestureActive
        let written = harness.clipboard.writes.count
        // A Library copy is written without the person: it must not show what a cover already hides on screen.
        if isCovering {
            seen.covers += 1
            if !copyWasRevoked { return "the Library copy was still allowed while a cover was drawn" }
        }
        guard case .copied = await model.export(.copy), harness.clipboard.writes.count == written + 1 else {
            seen.refusals += 1
            return harness.clipboard.writes.count == written ? nil : "an image was written, and reported as failed"
        }
        let image = try ContainerInspector.decodePixels(harness.clipboard.writes[written].bytes)
        if isCovering, editor.secretPixels(in: image) > 0 { return "the image shows what a cover hides on screen" }
        await harness.settle()
        guard model.showsOutputPreview else {
            if canvasIsEmpty { return "written while the canvas could not draw it" }
            guard let shown = model.baseImage else { return "written with nothing on the canvas" }
            seen.canvases += 1
            return try ContainerInspector.pixels(of: shown) == (await editor.base())
                ? nil : "the canvas shows another picture than the one written"
        }
        guard let shown = model.outputPreview else { return "written with an empty Output Preview" }
        seen.previews += 1
        return try ContainerInspector.pixels(of: shown) == image ? nil : "Output Preview shows another image"
    }
}
