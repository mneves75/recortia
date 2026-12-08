import Domain
import Foundation
import Testing

@Suite("Vignette Craft Domain: WCAG halo, ArrowFit, NotePlacement, StitchLayout, ProblemReportURL")
struct VignetteCraftDomainTests {
    @Test("Annotation.Style omits contrastOutline when off and preserves WCAG >= 4.58:1 halo pole")
    func annotationStyleHaloAndCompatibility() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let defaultStyle = Annotation.Style(stroke: .red, fill: nil, lineWidth: 4, opacity: 1)
        let explicitFalse = Annotation.Style(
            stroke: .red, fill: nil, lineWidth: 4, opacity: 1, contrastOutline: false)
        let enabled = Annotation.Style(stroke: .yellow, fill: nil, lineWidth: 4, opacity: 1, contrastOutline: true)

        #expect(!defaultStyle.hasContrastOutline)
        #expect(!explicitFalse.hasContrastOutline)
        #expect(enabled.hasContrastOutline)

        let defaultJSON = try encoder.encode(defaultStyle)
        let falseJSON = try encoder.encode(explicitFalse)
        #expect(defaultJSON == falseJSON)
        let text = try #require(String(data: defaultJSON, encoding: .utf8))
        #expect(!text.contains("contrastOutline"))

        let decoded = try JSONDecoder().decode(Annotation.Style.self, from: try encoder.encode(enabled))
        #expect(decoded.hasContrastOutline)

        let samples: [RGBA] = [
            .black, .white, .red, .yellow,
            RGBA(r: 0, g: 0, b: 255),
            RGBA(r: 118, g: 118, b: 118),
            RGBA(r: 20, g: 200, b: 160),
        ]
        for color in samples {
            let halo = Annotation.Style.contrastHaloColor(for: color)
            let high = max(color.relativeLuminance, halo.relativeLuminance)
            let low = min(color.relativeLuminance, halo.relativeLuminance)
            let ratio = (high + 0.05) / (low + 0.05)
            #expect(ratio >= 4.58, "halo contrast \(ratio) below theoretical bound for \(color)")
        }
    }

    @Test("ArrowFit straightens small tremor under 8 pt and fits swept arcs symmetrically")
    func arrowFitThresholdAndDirection() throws {
        let wobble = [
            Point<DocumentSpace>(x: 20, y: 100),
            Point<DocumentSpace>(x: 80, y: 104),
            Point<DocumentSpace>(x: 150, y: 95),
            Point<DocumentSpace>(x: 220, y: 100),
        ]
        #expect(ArrowFit.control(for: wobble) == nil)
        #expect(ArrowFit.control(for: [Point(x: 0, y: 0), Point(x: 100, y: 0)]) == nil)

        let bowDown = [
            Point<DocumentSpace>(x: 20, y: 100),
            Point<DocumentSpace>(x: 120, y: 140),
            Point<DocumentSpace>(x: 220, y: 100),
        ]
        let controlDown = try #require(ArrowFit.control(for: bowDown))
        let bendDown = ArrowCurve.bend(start: bowDown[0], end: bowDown[2], control: controlDown)
        #expect(abs(bendDown.y - 140) < 1e-6)
        #expect(abs(bendDown.x - 120) < 1e-6)

        let bowUp = [
            Point<DocumentSpace>(x: 20, y: 100),
            Point<DocumentSpace>(x: 120, y: 60),
            Point<DocumentSpace>(x: 220, y: 100),
        ]
        let controlUp = try #require(ArrowFit.control(for: bowUp))
        let bendUp = ArrowCurve.bend(start: bowUp[0], end: bowUp[2], control: controlUp)
        #expect(abs(bendUp.y - 60) < 1e-6)
    }

    @Test("NotePlacement stays inside canvas and falls back around edge-hugging shapes")
    func notePlacementBounds() {
        let canvas = Rect<DocumentSpace>(x: 0, y: 0, width: 600, height: 400)
        let centerRect = Rect<DocumentSpace>(x: 100, y: 150, width: 80, height: 60)
        let rightOrigin = NotePlacement.origin(beside: centerRect, in: canvas, fontSize: 20)
        #expect(rightOrigin.x > centerRect.maxX)
        #expect(canvas.contains(rightOrigin))

        let rightEdgeRect = Rect<DocumentSpace>(x: 500, y: 100, width: 90, height: 60)
        let belowOrigin = NotePlacement.origin(beside: rightEdgeRect, in: canvas, fontSize: 20)
        #expect(belowOrigin.y > rightEdgeRect.maxY)
        #expect(canvas.contains(belowOrigin))

        let bottomRightRect = Rect<DocumentSpace>(x: 500, y: 340, width: 90, height: 50)
        let leftOrigin = NotePlacement.origin(beside: bottomRightRect, in: canvas, fontSize: 20)
        #expect(leftOrigin.x < bottomRightRect.minX)
        #expect(canvas.contains(leftOrigin))

        let tinyCanvas = Rect<DocumentSpace>(x: 0, y: 0, width: 10, height: 10)
        let tinyOrigin = NotePlacement.origin(
            beside: Rect(x: 2, y: 2, width: 4, height: 4), in: tinyCanvas, fontSize: 20)
        #expect(tinyCanvas.contains(tinyOrigin))
    }

    @Test("StitchLayout enforces 2...12 items, maximizes scale within budget, and indexes 0..<N")
    func stitchLayoutBoundsAndBudget() throws {
        #expect(throws: StitchLayoutError.invalidCount) {
            _ = try StitchLayout.arrange(sizes: [PixelSize(width: 400, height: 300)])
        }
        #expect(throws: StitchLayoutError.invalidCount) {
            _ = try StitchLayout.arrange(sizes: Array(repeating: PixelSize(width: 100, height: 100), count: 13))
        }

        let fourSmall = Array(repeating: PixelSize(width: 800, height: 500), count: 4)
        let plan = try StitchLayout.arrange(sizes: fourSmall)
        #expect(plan.cells.count == 4)
        #expect(plan.cells.map(\.index) == [0, 1, 2, 3])
        #expect(plan.canvasSize.width <= StitchLayout.maxOutputSide)
        #expect(plan.canvasSize.height <= StitchLayout.maxOutputSide)
        #expect(plan.cells.allSatisfy { Int($0.frame.width) == 800 && Int($0.frame.height) == 500 })

        let twelveLarge = Array(repeating: PixelSize(width: 4000, height: 3000), count: 12)
        let shrunk = try StitchLayout.arrange(sizes: twelveLarge)
        #expect(shrunk.canvasSize.width <= StitchLayout.maxOutputSide)
        #expect(shrunk.canvasSize.height <= StitchLayout.maxOutputSide)
        #expect(shrunk.canvasSize.width * shrunk.canvasSize.height <= StitchLayout.maxOutputPixels)

        // Direct caller passing Int.max-scale maxSide/gap either succeeds safely or fails closed cleanly without overflowing.
        #expect(throws: StitchLayoutError.budgetExceeded) {
            _ = try StitchLayout.arrange(
                sizes: Array(repeating: PixelSize(width: 200, height: 150), count: 12),
                maxSide: Int.max, maxPixels: StitchLayout.maxOutputPixels, padding: 16, gap: Int.max / 4)
        }
        let validExtreme = try StitchLayout.arrange(
            sizes: Array(repeating: PixelSize(width: 200, height: 150), count: 12),
            maxSide: Int.max, maxPixels: StitchLayout.maxOutputPixels, padding: 16, gap: 16)
        #expect(validExtreme.cells.count == 12)
    }

    @Test("ProblemReportURL builds ExternalLinkPolicy-compliant URL with stripped unsafe tokens")
    func problemReportURLSanitized() throws {
        let url = try #require(
            ProblemReportURL.make(
                appVersion: "0.22.0\nEvil/Header", build: 38, macOSVersion: "26.0.1", hasDiagnosticsLog: true))
        #expect(ExternalLinkPolicy.canOpen(url))
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let body = comps.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        #expect(body.contains("0.22.0EvilHeader"))
        #expect(body.contains("26.0.1"))
        #expect(!body.contains("/Users/"))
    }
}
