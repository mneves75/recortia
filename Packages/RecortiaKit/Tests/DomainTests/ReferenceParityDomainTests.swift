import Domain
import Foundation
import Testing

@Suite("Reference parity domain types (G-02, G-06, G-08, G-09, G-10, G-11)")
struct ReferenceParityDomainTests {
    @Test("CanvasSnapping snaps moved rect to canvas center and sibling edge within threshold")
    func canvasSnappingMoveAndBypass() {
        let canvas = Size<DocumentSpace>(width: 400, height: 300)
        let sibling = Rect<DocumentSpace>(x: 80, y: 40, width: 60, height: 40)
        // Moving a 100×50 rect near horizontal center (x = 152 -> center 202, within 6 of 200)
        // and aligned with sibling top (y = 43, within 6 of 40).
        let raw = Rect<DocumentSpace>(x: 152, y: 43, width: 100, height: 50)
        let snapped = CanvasSnapping.snapMove(moving: raw, canvasSize: canvas, siblings: [sibling], threshold: 6)
        #expect(snapped.dx == -2)
        #expect(snapped.dy == -3)
        #expect(snapped.guides.contains { $0.axis == .vertical && $0.position == 200 })
        #expect(snapped.guides.contains { $0.axis == .horizontal && $0.position == 40 })

        // Far from all targets -> no snap, no guides.
        let far = Rect<DocumentSpace>(x: 12, y: 112, width: 50, height: 30)
        let unsnapped = CanvasSnapping.snapMove(moving: far, canvasSize: canvas, siblings: [sibling], threshold: 6)
        #expect(unsnapped.dx == 0 && unsnapped.dy == 0 && unsnapped.guides.isEmpty)
    }

    @Test("CanvasSnapping snaps resize coordinate to nearest edge")
    func canvasSnappingResizeEdge() {
        let canvas = Size<DocumentSpace>(width: 400, height: 300)
        let sibling = Rect<DocumentSpace>(x: 200, y: 50, width: 80, height: 40)
        let result = CanvasSnapping.snapCoordinate(
            277, axis: .vertical, crossMin: 40, crossMax: 120, canvasSize: canvas, siblings: [sibling], threshold: 6)
        #expect(result.value == 280)
        #expect(result.guide?.axis == .vertical)
        #expect(result.guide?.position == 280)
    }

    @Test("CanvasSnapping omits inverted guides when aligned targets lie completely off-canvas")
    func canvasSnappingOmitsOffCanvasGuides() {
        let canvas = Size<DocumentSpace>(width: 400, height: 300)
        let offCanvasSibling = Rect<DocumentSpace>(x: 100, y: 420, width: 80, height: 40)
        let offCanvasMoving = Rect<DocumentSpace>(x: 102, y: 421, width: 60, height: 30)
        let moved = CanvasSnapping.snapMove(
            moving: offCanvasMoving, canvasSize: canvas, siblings: [offCanvasSibling], threshold: 6)
        #expect(moved.guides.allSatisfy { $0.start < $0.end })
        #expect(!moved.guides.contains { $0.axis == .vertical })

        let resized = CanvasSnapping.snapCoordinate(
            99, axis: .vertical, crossMin: 420, crossMax: 460,
            canvasSize: canvas, siblings: [offCanvasSibling], threshold: 6)
        #expect(resized.value == 100)
        #expect(resized.guide == nil)

        // Vertical/horizontal positions outside 0...canvasSize must also suppress guides
        // even when their cross-axis span overlaps the canvas.
        let offAxisSibling = Rect<DocumentSpace>(x: -50, y: 40, width: 30, height: 40)
        let offAxisMoving = Rect<DocumentSpace>(x: -22, y: 40, width: 20, height: 40)
        let movedOffAxis = CanvasSnapping.snapMove(
            moving: offAxisMoving, canvasSize: canvas, siblings: [offAxisSibling], threshold: 6)
        #expect(!movedOffAxis.guides.contains { $0.axis == .vertical && $0.position == -20 })

        let resizedOffAxisX = CanvasSnapping.snapCoordinate(
            -21, axis: .vertical, crossMin: 40, crossMax: 80,
            canvasSize: canvas, siblings: [offAxisSibling], threshold: 6)
        #expect(resizedOffAxisX.value == -20)
        #expect(resizedOffAxisX.guide == nil)

        let offAxisYSibling = Rect<DocumentSpace>(x: 40, y: -50, width: 80, height: 30)
        let resizedOffAxisY = CanvasSnapping.snapCoordinate(
            -19, axis: .horizontal, crossMin: 40, crossMax: 120,
            canvasSize: canvas, siblings: [offAxisYSibling], threshold: 6)
        #expect(resizedOffAxisY.value == -20)
        #expect(resizedOffAxisY.guide == nil)
    }

    @Test("FramingAlignment positions content across all 9 grid anchors and Presentation.Inset expands card")
    func framingAlignmentAndInset() {
        let asset = ImageAssetInfo(
            id: AssetID(), pixelSize: PixelSize(width: 200, height: 100), origin: .imported)
        var doc = Document(asset: asset)

        doc.presentation = Presentation(
            background: .solid(.black), padding: 20, aspect: .square, balancesContent: false, alignment: .center)
        let centered = doc.outputFrame(exportScale: 1)
        #expect(centered.pixelSize == PixelSize(width: 240, height: 240))
        #expect(centered.contentOriginX == 20 && centered.contentOriginY == 70)

        doc.presentation.alignment = .topLeft
        let topLeft = doc.outputFrame(exportScale: 1)
        #expect(topLeft.contentOriginX == 20 && topLeft.contentOriginY == 20)

        doc.presentation.alignment = .bottomRight
        let bottomRight = doc.outputFrame(exportScale: 1)
        #expect(bottomRight.contentOriginX == 20 && bottomRight.contentOriginY == 120)

        doc.presentation = Presentation(
            background: .solid(.black), padding: 10, inset: Presentation.Inset(width: 15, color: .white))
        let insetFrame = doc.outputFrame(exportScale: 1)
        #expect(insetFrame.pixelSize == PixelSize(width: 250, height: 150))
        #expect(insetFrame.contentOriginX == 25 && insetFrame.contentOriginY == 25)
    }

    @Test("Presentation decodes legacy JSON without alignment or inset keys")
    func presentationLegacyCodable() throws {
        let legacy = """
            {"background":{"none":{}},"padding":24,"cornerRadius":12,"aspect":"free","balancesContent":true}
            """
        let decoded = try JSONDecoder().decode(Presentation.self, from: Data(legacy.utf8))
        #expect(decoded.alignment == .center)
        #expect(decoded.inset == nil)
        #expect(decoded.padding == 24 && decoded.cornerRadius == 12)
        #expect(Presentation.Inset(width: -1).isValid == false)
        #expect(Presentation.Inset(width: 65).isValid == false)
        #expect(Presentation.Inset(width: .nan).isValid == false)
        #expect(Presentation.Inset(width: 16).isValid == true)
    }

    @Test("Step annotations support outlined style, custom start numbers, and legacy decoding")
    func stepStyleAndCustomStart() throws {
        let step1 = Annotation(kind: .step(center: Point(x: 10, y: 10), number: 1, style: .outlined), style: .default)
        let step2 = Annotation(kind: .step(center: Point(x: 40, y: 10), number: 9, style: nil), style: .default)
        let list = [step1, step2]
        #expect(list.nextStepNumber(startingAt: 1) == 10)
        #expect([Annotation]().nextStepNumber(startingAt: 5) == 5)

        let renumbered = list.renumberingSteps(startingAt: 5)
        if case .step(_, let n1, let s1) = renumbered[0].kind, case .step(_, let n2, let s2) = renumbered[1].kind {
            #expect(n1 == 5 && s1 == .outlined)
            #expect(n2 == 6 && s2 == nil)
        } else {
            Issue.record("Expected step annotations after renumbering")
        }

        // Legacy step payload without `style` key decodes cleanly with nil style (.filled default).
        let encoded = try JSONEncoder().encode(step2)
        let decoded = try JSONDecoder().decode(Annotation.self, from: encoded)
        #expect(decoded == step2)
    }

    @Test("CosmeticObfuscation.Style.erase round-trips cleanly and stays cosmetic")
    func eraseStyleCodable() throws {
        let effect = CosmeticObfuscation(rect: Rect(x: 10, y: 20, width: 80, height: 40), style: .erase)
        let data = try JSONEncoder().encode(effect)
        let decoded = try JSONDecoder().decode(CosmeticObfuscation.self, from: data)
        #expect(decoded == effect)
        #expect(decoded.style == .erase)
    }

    @Test("New Preferences choices default safely, decode legacy blobs, and grant no side effects")
    func preferencesNewChoices() throws {
        let defaults = Preferences()
        #expect(defaults.downscalesRetinaExports == false)
        #expect(defaults.quickActionsTimeoutSeconds == 8)
        #expect(defaults.grantsSideEffects == false)

        var custom = defaults
        custom.downscalesRetinaExports = true
        custom.quickActionsTimeoutSeconds = 0
        #expect(custom.downscalesRetinaExports == true)
        #expect(custom.quickActionsTimeoutSeconds == 0)
        #expect(custom.grantsSideEffects == false)

        // Invalid timeout falls back to default 8.
        custom.quickActionsTimeoutSecondsChoice = 42
        #expect(custom.quickActionsTimeoutSeconds == 8)

        // Round-trip through JSON preserving optional keys.
        let data = try JSONEncoder().encode(defaults)
        let decoded = try JSONDecoder().decode(Preferences.self, from: data)
        #expect(decoded.downscalesRetinaExportsChoice == nil)
        #expect(decoded.quickActionsTimeoutSecondsChoice == nil)
    }
}
