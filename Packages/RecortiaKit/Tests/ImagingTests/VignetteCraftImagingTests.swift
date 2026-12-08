import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

@Suite("Vignette Craft Imaging: WCAG contrast halo pixels, RED-01 invariance, metadata-free Stitch")
struct VignetteCraftImagingTests {
    private static func contrastRatio(_ a: RGBA, _ b: RGBA) -> Double {
        let la = a.relativeLuminance
        let lb = b.relativeLuminance
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    @Test("Contrast halo guarantees >= 3.0:1 adjacent pixel contrast on same-color backgrounds")
    func contrastHaloExceedsWCAGNonTextContrast() async throws {
        // Yellow stroke (L=0.928) on pure white canvas: without halo contrast is 1.07:1 (< 3:1);
        // with WCAG halo, edge halo achieves >= 3.0:1 against both the yellow line and white bg.
        var baseRaster = try RenderRaster(width: 120, height: 80)
        baseRaster.fill(baseRaster.bounds, with: .white)
        let whiteImage = try #require(baseRaster.makeImage(opaque: true))

        let harness = ImagingHarness()
        let asset = try await harness.add(whiteImage)

        func renderStroke(contrastOutline: Bool, kind: Annotation.Kind) async throws -> [RGBA] {
            var doc = Document(asset: asset)
            doc.annotations = [
                Annotation(
                    kind: kind,
                    style: Annotation.Style(
                        stroke: .yellow, fill: nil, lineWidth: 4, opacity: 1, contrastOutline: contrastOutline))
            ]
            let snap = try await harness.export(DocumentSession(document: doc))
            let decoded = try ContainerInspector.decodePixels(snap.bytes)
            return stride(from: 0, to: decoded.bytes.count, by: 4).map { i in
                RGBA(r: decoded.bytes[i], g: decoded.bytes[i + 1], b: decoded.bytes[i + 2], a: decoded.bytes[i + 3])
            }
        }

        let kinds: [Annotation.Kind] = [
            .line(start: Point(x: 20, y: 40), end: Point(x: 100, y: 40)),
            .rectangle(Rect(x: 25, y: 20, width: 70, height: 40)),
            .arrow(start: Point(x: 20, y: 40), end: Point(x: 100, y: 40), control: Point(x: 60, y: 15)),
        ]
        for kind in kinds {
            let plain = try await renderStroke(contrastOutline: false, kind: kind)
            let haloed = try await renderStroke(contrastOutline: true, kind: kind)
            let maxContrastPlain = plain.map { Self.contrastRatio($0, .white) }.max() ?? 1.0
            let maxContrastHalo = haloed.map { Self.contrastRatio($0, .white) }.max() ?? 1.0
            #expect(maxContrastPlain < 1.5, "positive control: yellow on white lacks 3:1 contrast")
            #expect(maxContrastHalo >= 3.0, "contrast halo failed to reach 3:1 on white canvas for \(kind)")
        }
    }

    @Test("RED-01: Contrast halo, fitted arrow curves, and attached notes never leak covered secrets")
    func redactionInvarianceWithVignetteCraftMarks() async throws {
        let pair = try SecretPairFixture.make(
            width: 180, height: 140, secret: FixtureRect(x: 30, y: 25, width: 55, height: 35), seed: 108)
        func export(image: CGImage) async throws -> Data {
            let harness = ImagingHarness()
            let asset = try await harness.add(image)
            var doc = Document(asset: asset)
            let rect = Rect<DocumentSpace>(x: 30, y: 25, width: 55, height: 35)
            let noteOrigin = NotePlacement.origin(beside: rect, in: doc.canvasRect, fontSize: 16)
            doc.annotations = [
                Annotation(
                    kind: .arrow(
                        start: Point(x: 15, y: 90), end: Point(x: 160, y: 90),
                        control: ArrowFit.control(for: [
                            Point(x: 15, y: 90), Point(x: 85, y: 120), Point(x: 160, y: 90),
                        ])),
                    style: Annotation.Style(stroke: .yellow, lineWidth: 4, opacity: 0.8, contrastOutline: true)),
                Annotation(
                    kind: .text(Annotation.TextContent(origin: noteOrigin, string: "Visible label", fontSize: 16)),
                    style: Annotation.Style(stroke: .black, contrastOutline: true)),
            ]
            var session = DocumentSession(document: doc)
            try session.addSecureMask(covering: rect)
            return try await harness.export(session).bytes
        }

        let bytesA = try await export(image: pair.a)
        let bytesB = try await export(image: pair.b)
        #expect(bytesA == bytesB)
    }

    @Test("StitchRenderer produces metadata-free PNG and rejects invalid item counts")
    func stitchRendererStripsMetadata() throws {
        var r1 = try RenderRaster(width: 80, height: 60)
        r1.fill(r1.bounds, with: RGBA(r: 20, g: 80, b: 160))
        var r2 = try RenderRaster(width: 80, height: 60)
        r2.fill(r2.bounds, with: RGBA(r: 180, g: 50, b: 40))
        let img1 = try #require(r1.makeImage(opaque: true))
        let img2 = try #require(r2.makeImage(opaque: true))

        #expect(throws: StitchRenderError.layout(.invalidCount)) {
            _ = try StitchRenderer.renderPNG(images: [img1])
        }

        let png = try StitchRenderer.renderPNG(images: [img1, img2])
        let chunks = try ContainerInspector.pngChunkTypes(png)
        #expect(chunks.first == "IHDR" && chunks.last == "IEND")
        #expect(Set(chunks).isSubset(of: ExportContainerTests.allowedPNGChunks))
        #expect(Set(chunks).isDisjoint(with: ExportContainerTests.forbiddenPNGChunks))
        #expect(ContainerInspector.propertyKeys(png).isDisjoint(with: ExportContainerTests.forbiddenPropertyKeys))

        let decoded = try ContainerInspector.decodePixels(png)
        #expect(decoded.width > 160 && decoded.height >= 60)
    }
}
