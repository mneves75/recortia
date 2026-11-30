import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

@Suite("Reference parity imaging & RED invariance (G-01..G-04, G-07..G-09)")
struct ReferenceParityImagingTests {
    private static func makeCanvas(width: Int, height: Int, fill: RGBA, draw: (inout RenderRaster) -> Void = { _ in })
        throws -> CGImage
    {
        var raster = try RenderRaster(width: width, height: height)
        raster.fill(raster.bounds, with: fill)
        draw(&raster)
        return try #require(raster.makeImage())
    }

    @Test("G-01: vImage box blur is deterministic, smooths edges, leaves outside untouched, and honors RED-01")
    func vImageBlurDeterminismAndRedactionInvariance() async throws {
        let pair = try RedactionFixtures.pair(seed: 13)
        let h = ImagingHarness()
        let a1 = try await h.add(pair.a)
        let a2 = try await h.add(pair.b)

        func makeSession(_ asset: ImageAssetInfo) throws -> DocumentSession {
            var doc = Document(asset: asset)
            doc.obfuscations = [
                CosmeticObfuscation(
                    rect: Rect(
                        x: Double(RedactionFixtures.secret.x - 8), y: Double(RedactionFixtures.secret.y - 6),
                        width: Double(RedactionFixtures.secret.width + 16),
                        height: Double(RedactionFixtures.secret.height + 12)),
                    style: .blur(radius: 6))
            ]
            return try RedactionFixtures.session(doc, maskRect: RedactionFixtures.secret.documentRect)
        }

        let snapA1 = try await h.export(try makeSession(a1))
        let snapA2 = try await h.export(try makeSession(a1))
        let snapB = try await h.export(try makeSession(a2))
        #expect(snapA1.bytes == snapA2.bytes, "vImage blur must be byte-deterministic")
        #expect(snapA1.bytes == snapB.bytes, "RED-01: secret pixels under mask must never leak through blur")

        // Prove blur actually smooths a sharp step edge (cannot pass if blur is a no-op).
        let stepImg = try Self.makeCanvas(width: 40, height: 20, fill: .black) { raster in
            raster.fill(PixelRect(x: 20, y: 0, width: 20, height: 20), with: .white)
        }
        var blurRaster = try RenderRaster(image: stepImg)
        RenderEffects.blur(&blurRaster, rect: PixelRect(x: 10, y: 0, width: 20, height: 20), radius: 3)
        let blurredPx = try pixels(try #require(blurRaster.makeImage()))
        #expect(blurredPx.pixel(x: 19, y: 10).r > 20 && blurredPx.pixel(x: 19, y: 10).r < 235)
        #expect(blurredPx.pixel(x: 20, y: 10).r > 20 && blurredPx.pixel(x: 20, y: 10).r < 235)
        #expect(blurredPx.pixel(x: 2, y: 10).r == 0 && blurredPx.pixel(x: 37, y: 10).r == 255)

        // Budget check charges blur scratch pixels and rejects oversized magnified erase above 384 MiB.
        let scratch = RenderEffects.blurScratchPixels(regionWidth: 200, regionHeight: 100, radii: [4, 4, 5])
        #expect(scratch >= 2 * 200 * 100)
        let bigAsset = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 5000, height: 5000), origin: .imported)
        var overBudgetDoc = Document(asset: bigAsset)
        overBudgetDoc.canvasSize = Size(width: 6000, height: 6000)
        overBudgetDoc.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 0, y: 0, width: 6000, height: 6000), style: .erase)
        ]
        overBudgetDoc.callouts = [
            Callout(
                kind: .magnifier(
                    source: Rect(x: 0, y: 0, width: 6000, height: 6000),
                    destination: Rect(x: 0, y: 0, width: 6000, height: 6000)))
        ]
        #expect(throws: RenderError.self) {
            try RenderEngine.checkBudget(
                overBudgetDoc, sources: [:], outputSize: PixelSize(width: 6000, height: 6000),
                map: .identity, presented: false, drawsCallouts: true, watermarkOpacityLayer: false)
        }
    }

    @Test("G-02: Erase interpolates perimeter background cleanly and honors RED-01 secret-pair invariance")
    func eraseInterpolationAndRedactionInvariance() async throws {
        // Foreign bright red box inside uniform blue field -> erased cleanly back to blue.
        let bg = RGBA(r: 40, g: 120, b: 200, a: 255)
        let image = try Self.makeCanvas(width: 80, height: 60, fill: bg) { raster in
            raster.fill(PixelRect(x: 24, y: 18, width: 20, height: 16), with: RGBA(r: 255, g: 0, b: 0, a: 255))
        }
        let h = ImagingHarness()
        let asset = try await h.add(image)
        var doc = Document(asset: asset)
        doc.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 24, y: 18, width: 20, height: 16), style: .erase)
        ]
        let snap = try await h.export(DocumentSession(document: doc))
        let px = try decoded(snap)
        let center = px.pixel(x: 34, y: 26)
        #expect(abs(Int(center.r) - Int(bg.r)) <= 2)
        #expect(abs(Int(center.g) - Int(bg.g)) <= 2)
        #expect(abs(Int(center.b) - Int(bg.b)) <= 2)
        // Pixel outside rect untouched.
        let outside = px.pixel(x: 4, y: 4)
        #expect(outside.r == bg.r && outside.g == bg.g && outside.b == bg.b)

        // RED-01: secret pixels under a secure mask overlapping/adjacent to Erase produce byte-identical output.
        let pair = try RedactionFixtures.pair(seed: 19)
        let a = try await h.add(pair.a)
        let b = try await h.add(pair.b)
        func maskedErase(_ info: ImageAssetInfo) throws -> DocumentSession {
            var d = Document(asset: info)
            d.obfuscations = [
                CosmeticObfuscation(
                    rect: Rect(
                        x: Double(RedactionFixtures.secret.x - 4), y: Double(RedactionFixtures.secret.y - 4),
                        width: Double(RedactionFixtures.secret.width + 8),
                        height: Double(RedactionFixtures.secret.height + 8)),
                    style: .erase)
            ]
            return try RedactionFixtures.session(d, maskRect: RedactionFixtures.secret.documentRect)
        }
        let expA = try await h.export(try maskedErase(a))
        let expB = try await h.export(try maskedErase(b))
        #expect(expA.bytes == expB.bytes, "RED-01: Erase must sample only sanitized pixels")
    }

    @Test("G-03: AutoCrop trims uniform outer margins and refuses uniform/already-tight images")
    func autoCropMarginsAndGuards() throws {
        let padded = try Self.makeCanvas(width: 120, height: 90, fill: .white) { raster in
            raster.fill(PixelRect(x: 20, y: 15, width: 70, height: 50), with: RGBA(r: 30, g: 60, b: 90, a: 255))
        }
        let trimmed = AutoCrop.trimmedRect(of: padded)
        #expect(trimmed == PixelRect(x: 20, y: 15, width: 70, height: 50))

        // Uniform image has nothing to keep -> returns nil.
        let uniform = try Self.makeCanvas(width: 100, height: 100, fill: .white)
        #expect(AutoCrop.trimmedRect(of: uniform) == nil)

        // Tiny content smaller than minimumSide -> returns nil.
        let tiny = try Self.makeCanvas(width: 100, height: 100, fill: .white) { raster in
            raster.fill(PixelRect(x: 48, y: 48, width: 4, height: 4), with: .black)
        }
        #expect(AutoCrop.trimmedRect(of: tiny) == nil)
    }

    @Test("G-04: EdgeRuler measures exact horizontal and vertical spans inside contrasting bounds")
    func edgeRulerSpans() throws {
        let image = try Self.makeCanvas(width: 100, height: 80, fill: .black) { raster in
            raster.fill(PixelRect(x: 20, y: 10, width: 50, height: 40), with: .white)
        }
        let m = try #require(EdgeRuler.measure(in: image, atX: 40, y: 30))
        #expect(m.leftEdge == 20 && m.rightEdge == 70 && m.horizontalSpan == 50)
        #expect(m.topEdge == 10 && m.bottomEdge == 50 && m.verticalSpan == 40)
        #expect(EdgeRuler.measure(in: image, atX: -1, y: 30) == nil)
        #expect(EdgeRuler.measure(in: image, atX: 100, y: 30) == nil)
    }

    @Test("G-07: Highlighter multiply blend keeps dark text readable while tinting white background")
    func highlighterMultiplyContrast() async throws {
        let image = try Self.makeCanvas(width: 100, height: 60, fill: .white) { raster in
            // Dark text bar across the middle.
            raster.fill(PixelRect(x: 20, y: 26, width: 60, height: 8), with: RGBA(r: 0, g: 0, b: 0, a: 255))
        }
        let h = ImagingHarness()
        let asset = try await h.add(image)
        var doc = Document(asset: asset)
        doc.annotations = [
            Annotation(
                kind: .highlighter([Point(x: 10, y: 30), Point(x: 90, y: 30)]),
                style: Annotation.Style(
                    stroke: RGBA(r: 255, g: 230, b: 0, a: 255), lineWidth: 24, opacity: 0.5))
        ]
        let snap = try await h.export(DocumentSession(document: doc))
        let px = try decoded(snap)
        // Dark text underneath remains very dark (multiply does not add bright milky yellow on top of black).
        let textPixel = px.pixel(x: 50, y: 30)
        #expect(textPixel.r < 30 && textPixel.g < 30 && textPixel.b < 30)
        // White background inside stroke is tinted yellow (blue channel drops noticeably).
        let bgPixel = px.pixel(x: 50, y: 22)
        #expect(bgPixel.r > 240 && bgPixel.g > 220 && bgPixel.b < 160)
    }

    @Test("G-08: Framing auto-edge inset samples only sanitized pixels (RED-01) and alignment shifts output")
    func framingInsetAndAlignmentRedactionInvariance() async throws {
        let pair = try RedactionFixtures.pair(seed: 29, secret: FixtureRect(x: 0, y: 0, width: 32, height: 24))
        let h = ImagingHarness()
        let a = try await h.add(pair.a)
        let b = try await h.add(pair.b)

        func makeFramed(_ info: ImageAssetInfo, alignment: FramingAlignment) throws -> DocumentSession {
            var doc = Document(asset: info)
            doc.presentation = Presentation(
                background: .solid(RGBA(r: 20, g: 20, b: 30)),
                padding: 20, cornerRadius: 10, aspect: .square, balancesContent: false,
                alignment: alignment, inset: Presentation.Inset(width: 12, color: nil))
            return try RedactionFixtures.session(doc, maskRect: Rect(x: 0, y: 0, width: 32, height: 24))
        }

        let expA = try await h.export(try makeFramed(a, alignment: .topLeft))
        let expB = try await h.export(try makeFramed(b, alignment: .topLeft))
        #expect(expA.bytes == expB.bytes, "RED-01: auto-edge inset must never sample masked secret pixels")

        let expBR = try await h.export(try makeFramed(a, alignment: .bottomRight))
        #expect(expA.bytes != expBR.bytes, "Framing alignment must change rendered placement")
    }

    @Test("G-09: Outlined step badge renders distinctly from filled step badge")
    func outlinedStepRendering() async throws {
        let image = try Self.makeCanvas(width: 100, height: 100, fill: .white)
        let h = ImagingHarness()
        let asset = try await h.add(image)

        var filledDoc = Document(asset: asset)
        filledDoc.annotations = [
            Annotation(kind: .step(center: Point(x: 50, y: 50), number: 3, style: .filled), style: .default)
        ]
        var outlinedDoc = Document(asset: asset)
        outlinedDoc.annotations = [
            Annotation(kind: .step(center: Point(x: 50, y: 50), number: 3, style: .outlined), style: .default)
        ]
        let filledSnap = try await h.export(DocumentSession(document: filledDoc))
        let outlinedSnap = try await h.export(DocumentSession(document: outlinedDoc))
        #expect(filledSnap.bytes != outlinedSnap.bytes)
    }
}
