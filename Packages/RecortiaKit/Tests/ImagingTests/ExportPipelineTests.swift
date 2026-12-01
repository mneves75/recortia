import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

@Suite("EXP-01: single export pipeline and visual fidelity")
struct ExportPipelineTests {
    /// A 20x10 opaque chart on a 30x14 canvas at 50% layer opacity: transparent margin + half alpha.
    private func translucentSession(_ harness: ImagingHarness) async throws -> DocumentSession {
        let asset = try await harness.add(try ChartFixture.solid(width: 20, height: 10, color: color(200, 40, 80)))
        let layer = ImageLayer(assetID: asset.id, opacity: 0.5)
        return DocumentSession(
            document: Document(assets: [asset.id: asset], canvasSize: Size(width: 30, height: 14), layers: [layer]))
    }

    @Test("PNG keeps alpha: transparent canvas stays transparent and layer opacity becomes pixel alpha")
    func pngAlpha() async throws {
        let harness = ImagingHarness()
        let snapshot = try await harness.export(try await translucentSession(harness))
        let p = try decoded(snapshot)
        #expect(p.pixel(x: 25, y: 12) == color(0, 0, 0, 0))
        let half = p.straight(x: 5, y: 5)
        #expect(abs(Int(half.a) - 128) <= 1)
        #expect(half.distance(to: color(200, 40, 80, half.a)) <= 2)
    }

    @Test("JPEG flattens transparency against the declared background")
    func jpegBackground() async throws {
        let harness = ImagingHarness()
        let background = RGBA(r: 0, g: 128, b: 255)
        let snapshot = try await harness.export(
            try await translucentSession(harness), ExportOptions(format: .jpeg(quality: 1), jpegBackground: background))
        let p = try decoded(snapshot)
        #expect(p.pixel(x: 27, y: 12).distance(to: color(0, 128, 255)) <= 4)
        #expect(p.pixel(x: 5, y: 5).distance(to: color(100, 84, 168)) <= 5)  // 50% over the background
        #expect(p.pixel(x: 5, y: 5).a == 255)
    }

    @Test("Invalid export options are rejected before rendering")
    func invalidOptions() async throws {
        let harness = ImagingHarness()
        let session = try await translucentSession(harness)
        await #expect(throws: ExportError.invalidOptions(.invalidScale)) {
            try await harness.export(session, ExportOptions(scale: 0))
        }
        await #expect(throws: ExportError.invalidOptions(.invalidQuality)) {
            try await harness.export(session, ExportOptions(format: .jpeg(quality: 1.5)))
        }
        await #expect(throws: ExportError.invalidOptions(.translucentJPEGBackground)) {
            try await harness.export(session, ExportOptions(format: .jpeg(quality: 0.5), jpegBackground: .clear))
        }
    }

    @Test("Preview geometry (renderBase + AnnotationRenderer) matches export geometry")
    func previewMatchesExport() async throws {
        let scale = 2.0
        let harness = ImagingHarness()
        let asset = try await harness.add(try ChartFixture.geometryChart(width: 60, height: 40))
        var document = Document(asset: asset)
        document.annotations = [
            Annotation(kind: .rectangle(Rect(x: 4, y: 4, width: 20, height: 12)), style: .default),
            Annotation(kind: .arrow(start: Point(x: 30, y: 30), end: Point(x: 55, y: 6)), style: .default),
            Annotation(kind: .text(.init(origin: Point(x: 5, y: 22), string: "Olá ✓", fontSize: 10)), style: .default),
        ]
        document.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 40, y: 25, width: 15, height: 10), style: .blur(radius: 2))
        ]
        document.masks = [
            SecureMask(
                outputRect: Rect(x: 44, y: 30, width: 8, height: 6),
                sourceRegions: [asset.id: [PixelRect(x: 44, y: 30, width: 8, height: 6)]], fill: .black)
        ]

        let exported = try await harness.renderer.render(document, scale: scale)
        let base = try await harness.renderer.renderBase(document, scale: scale)
        #expect(base.width == exported.width && base.height == exported.height)

        let context = try #require(ChartFixture.context(width: base.width, height: base.height))
        context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        context.translateBy(x: 0, y: CGFloat(base.height))
        context.scaleBy(x: scale, y: -scale)
        try AnnotationRenderer.draw(document.annotations, in: context)
        let preview = try #require(context.makeImage())
        #expect(try pixels(preview) == pixels(exported))
    }
}

@Suite("Render budget and isolation")
struct RenderBudgetTests {
    @Test("Oversized outputs are refused before any allocation")
    func budgetIsEnforced() async throws {
        let harness = ImagingHarness()
        let asset = try await harness.add(try ChartFixture.solid(width: 10, height: 10, color: color(1, 2, 3)))
        var document = Document(asset: asset)
        document.canvasSize = Size(width: 30_000, height: 30_000)
        await #expect(throws: RenderError.self) { try await harness.renderer.render(document, scale: 1) }
        do {
            _ = try await harness.renderer.render(document, scale: 1)
        } catch {
            guard case .budgetExceeded(let estimated, let limit) = error else {
                Issue.record("expected budgetExceeded, got \(error)")
                return
            }
            #expect(estimated > limit)
        }
        #expect(RenderLimits.maxOutputPixels == ImportLimits.maxPixelArea)
        #expect(RenderLimits.maxWorkingBytes <= 512 * 1024 * 1024)
    }

    @Test("A base render does not count magnifier scratch it never draws")
    func baseBudgetIgnoresCallouts() async throws {
        let harness = ImagingHarness()
        let asset = try await harness.add(try ChartFixture.solid(width: 10, height: 10, color: color(1, 2, 3)))
        var document = Document(asset: asset)
        // 36 M output pixels fit the 384 MiB budget; magnifying a 3000 × 3000 blurred region to the
        // full canvas doubles the blur radius and needs 72 M scratch pixels on top, which does not fit.
        document.canvasSize = Size(width: 6_000, height: 6_000)
        document.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 0, y: 0, width: 3_000, height: 3_000), style: .blur(radius: 2))
        ]
        document.callouts = [
            Callout(
                kind: .magnifier(
                    source: Rect(x: 0, y: 0, width: 3_000, height: 3_000),
                    destination: Rect(x: 0, y: 0, width: 6_000, height: 6_000)))
        ]
        let base = try await harness.renderer.renderBase(document, scale: 1)
        #expect(base.width == 6_000 && base.height == 6_000)
        do {
            _ = try await harness.renderer.render(document, scale: 1)
            Issue.record("the full render draws the magnifier and must refuse its scratch")
        } catch {
            guard case .budgetExceeded(let estimated, let limit) = error else {
                Issue.record("expected budgetExceeded, got \(error)")
                return
            }
            #expect(estimated > limit)
        }
    }

    @Test("The budget counts the widest row a mask fill writes")
    func budgetCountsFillRow() throws {
        // Two distinct 32,768 × 1,024 sources plus an output of that size are exactly 384 MiB, so the
        // temporary fill row is what tips the estimate over the limit.
        let width = 32_768, height = 1_024
        let a = AssetID(), b = AssetID()
        let gray = try #require(CGColorSpace(name: CGColorSpace.linearGray))
        let provider = try #require(CGDataProvider(data: Data(count: width / 8 * height) as CFData))
        // checkBudget reads only the dimensions, so a 1-bit image stands in for each source.
        let image = try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: width / 8,
                space: gray, bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
        let size = PixelSize(width: width, height: height)
        func check(_ layers: [AssetID]) throws(RenderError) {
            let document = Document(
                assets: [:], canvasSize: Size(width: Double(width), height: Double(height)),
                layers: layers.map { ImageLayer(assetID: $0) })
            try RenderEngine.checkBudget(
                document, sources: [a: image, b: image], outputSize: size, map: .identity, presented: false,
                drawsCallouts: false)
        }
        #expect(throws: Never.self) { try check([a]) }
        #expect(throws: RenderError.self) { try check([a, b]) }
    }

    @Test("The budget charges blur scratch + colSums and magnifier blur scratch against the 384 MiB limit (H6)")
    func budgetCountsBlurScratchAndMagnifierBlur() throws {
        let gray = try #require(CGColorSpace(name: CGColorSpace.linearGray))
        func standIn(width: Int, height: Int) throws -> CGImage {
            let rowBytes = (width + 7) / 8
            let provider = try #require(CGDataProvider(data: Data(count: rowBytes * height) as CFData))
            return try #require(
                CGImage(
                    width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: rowBytes,
                    space: gray, bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent))
        }

        // Case 1: 6000x5000 (30 MP) source + output + full-frame blur allocates source + output +
        // pixels + scratch + colSums (~457.88 MiB > 384 MiB), so checkBudget must reject it.
        let id = AssetID()
        let image = try standIn(width: 6_000, height: 5_000)
        let fullSize = PixelSize(width: 6_000, height: 5_000)
        var blurDoc = Document(
            assets: [:], canvasSize: Size(width: 6_000, height: 5_000), layers: [ImageLayer(assetID: id)])
        blurDoc.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 0, y: 0, width: 6_000, height: 5_000), style: .blur(radius: 4))
        ]
        do {
            try RenderEngine.checkBudget(
                blurDoc, sources: [id: image], outputSize: fullSize, map: .identity, presented: false,
                drawsCallouts: false)
            Issue.record("expected budgetExceeded for full-frame blur exceeding 384 MiB")
        } catch {
            guard case .budgetExceeded(let estimated, let limit) = error else {
                Issue.record("expected budgetExceeded, got \(error)")
                return
            }
            #expect(estimated > limit)
        }

        // Positive control: pixelate allocates only one region buffer (~343.35 MiB <= 384 MiB).
        var pixelateDoc = blurDoc
        pixelateDoc.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 0, y: 0, width: 6_000, height: 5_000), style: .pixelate(blockSize: 8))
        ]
        #expect(throws: Never.self) {
            try RenderEngine.checkBudget(
                pixelateDoc, sources: [id: image], outputSize: fullSize, map: .identity, presented: false,
                drawsCallouts: false)
        }

        // Case 2: magnifier with a blur obfuscation requires 3 * area + 4 * width scratch.
        // Without blur: 32M + 256 + 8000 + 2 * 24M = 80M px (~305 MiB <= 384 MiB).
        // With blur: 32M + 256 + 8000 + 3 * 24M + 24000 = 104M px (~397 MiB > 384 MiB).
        let smallID = AssetID()
        let small = try standIn(width: 16, height: 16)
        let wideSize = PixelSize(width: 8_000, height: 4_000)
        var magDoc = Document(
            assets: [:], canvasSize: Size(width: 8_000, height: 4_000), layers: [ImageLayer(assetID: smallID)])
        magDoc.callouts = [
            Callout(
                kind: .magnifier(
                    source: Rect(x: 0, y: 0, width: 100, height: 100),
                    destination: Rect(x: 0, y: 0, width: 6_000, height: 4_000)))
        ]
        #expect(throws: Never.self) {
            try RenderEngine.checkBudget(
                magDoc, sources: [smallID: small], outputSize: wideSize, map: .identity, presented: false,
                drawsCallouts: true)
        }
        magDoc.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 0, y: 0, width: 100, height: 100), style: .blur(radius: 2))
        ]
        do {
            try RenderEngine.checkBudget(
                magDoc, sources: [smallID: small], outputSize: wideSize, map: .identity, presented: false,
                drawsCallouts: true)
            Issue.record("expected budgetExceeded for magnifier + blur exceeding 384 MiB")
        } catch {
            guard case .budgetExceeded(let estimated, let limit) = error else {
                Issue.record("expected budgetExceeded, got \(error)")
                return
            }
            #expect(estimated > limit)
        }
    }

    @Test("Assets missing from the store are an error, not a blank render")
    func missingAsset() async throws {
        let harness = ImagingHarness()
        let other = ImagingHarness()
        let asset = try await other.add(try ChartFixture.solid(width: 10, height: 10, color: color(1, 2, 3)))
        await #expect(throws: RenderError.missingPixels) {
            try await harness.renderer.render(Document(asset: asset), scale: 1)
        }
        await other.store.remove(asset.id)
        await #expect(throws: RenderError.missingPixels) {
            try await other.renderer.render(Document(asset: asset), scale: 1)
        }
    }

}
