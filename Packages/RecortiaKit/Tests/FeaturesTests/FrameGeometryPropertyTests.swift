import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Features

/// Where things lie, for any document: the frame around an image, and the canvas around its objects.
@Suite("Nothing is cut off, and a frame is as wide as it was set, for any document")
@MainActor
struct FrameGeometryPropertyTests {
    @Test("Every side of a frame keeps its padding, and a preset keeps its ratio")
    func framesKeepTheirPadding() throws {
        let decoder = try RandomDecoder(seed: 0xF4A3, typesIn: "Packages/RecortiaKit/Sources/Domain")
        var random = SeededGenerator(seed: 0xF4A3)
        var checked = 0
        for round in 0..<6_000 {
            var document = Document(
                assets: [:],
                canvasSize: Size(
                    width: Double(Int.random(in: 1...3_000, using: &random)),
                    height: Double(Int.random(in: 1...3_000, using: &random))), layers: [])
            document.presentation = try decoder.next(Presentation.self)
            document.presentation.padding = Self.length(upTo: 200, &random)
            if Bool.random(using: &random) { document.resizeScale = Double.random(in: 0.1...3, using: &random) }
            if Bool.random(using: &random) {
                document.crop = Rect(
                    x: 0, y: 0, width: max(1, Self.length(upTo: document.canvasSize.width, &random)),
                    height: max(1, Self.length(upTo: document.canvasSize.height, &random)))
            }
            let exportScale = Double(Int.random(in: 1...3, using: &random))
            let frame = document.outputFrame(exportScale: exportScale)
            guard !frame.pixelSize.isEmpty else { continue }
            checked += 1
            let scale = exportScale * document.resizeScale
            let padding = document.presentation.padding * scale
            let width = document.contentRect.width * scale, height = document.contentRect.height * scale
            // The image starts on a whole pixel, so the first sides can be less than one pixel narrower.
            let first: [Double] = [frame.contentOriginX, frame.contentOriginY]
            // Without a preset the whole output is rounded to the nearest pixel.
            let slack: Double = document.presentation.aspect.ratio == nil ? 0.5 : 0
            let last: [Double] = [
                Double(frame.pixelSize.width) - frame.contentOriginX - width,
                Double(frame.pixelSize.height) - frame.contentOriginY - height,
            ]
            let isKept = first.allSatisfy { $0 > padding - 1 } && last.allSatisfy { $0 > padding - slack - 1e-6 }
            #expect(
                isKept,
                """
                round \(round): \(document.presentation.aspect), \(document.presentation.alignment), scale \(scale): \
                margins \(first + last) for a padding of \(padding)
                """)
            guard let ratio = document.presentation.aspect.ratio else { continue }
            #expect(
                frame.pixelSize.width * ratio.height == frame.pixelSize.height * ratio.width,
                "round \(round): \(frame.pixelSize) is not \(ratio.width):\(ratio.height)")
        }
        #expect(checked > 4_000, "only \(checked) frames had a size")
    }

    @Test("Fit Canvas keeps every object, whole and where it was")
    func fitCanvasKeepsEveryObject() throws {
        var random = SeededGenerator(seed: 0xF17)
        var outside: Set<EditorItemKind> = []
        for round in 0..<60 {
            let harness = EditorHarness()
            let model = harness.model
            defer { model.close() }
            let size = model.document.canvasSize
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                guard let tool = EditorTool.allCases.randomElement(using: &random) else { continue }
                model.selectTool(tool)
                let x = Double.random(in: 0...size.width - 60, using: &random).rounded()
                let y = Double.random(in: 0...size.height - 60, using: &random).rounded()
                harness.drag((x, y), (x + 50, y + 40))
                if model.textEditing != nil { model.commitTextEditing("Text") }
            }
            model.selectTool(.select)
            for item in model.listItems {
                let far = item.frame.offsetBy(
                    dx: Double.random(in: -300...300, using: &random).rounded(),
                    dy: Double.random(in: -300...300, using: &random).rounded())
                model.setFrame(far, for: item.id)
            }
            let before = model.listItems
            outside.formUnion(before.filter { !Self.isInside($0.frame, model.document.canvasRect) }.map(\.kind))
            model.fitCanvasToContent()
            let canvas = model.document.canvasRect, after = model.listItems
            #expect(after.map(\.id) == before.map(\.id), "round \(round)")
            guard let first = after.first, let old = before.first else { continue }
            let step = (x: first.frame.minX - old.frame.minX, y: first.frame.minY - old.frame.minY)
            for (old, new) in zip(before, after) {
                #expect(
                    Self.isInside(new.frame, canvas),
                    "round \(round): \(new.kind) at \(new.frame) is cut off by \(canvas)")
                let against = max(
                    abs(new.frame.minX - old.frame.minX - step.x), abs(new.frame.minY - old.frame.minY - step.y))
                #expect(against < 1e-6, "round \(round): \(new.kind) moved against the others")
            }
        }
        #expect(outside.count >= 10, "only these were outside the canvas: \(outside)")
    }

    private static func isInside(_ frame: Rect<DocumentSpace>, _ canvas: Rect<DocumentSpace>) -> Bool {
        let beyond = [
            canvas.minX - frame.minX, canvas.minY - frame.minY, frame.maxX - canvas.maxX, frame.maxY - canvas.maxY,
        ]
        return beyond.allSatisfy { $0 < 1e-6 }
    }

    /// A whole length, a half one, or any: the last two are what a resize or a drag leaves.
    private static func length(upTo most: Double, _ random: inout SeededGenerator) -> Double {
        switch Int.random(in: 0...3, using: &random) {
        case 0: 0
        case 1: Double.random(in: 0...most, using: &random).rounded()
        case 2: (Double.random(in: 0...most, using: &random) * 2).rounded() / 2
        default: Double.random(in: 0...most, using: &random)
        }
    }
}
