import CoreGraphics
import Domain
import Foundation
import Imaging
import RecortiaFixtures
import Testing

@testable import Features

// Failure modes (EXP-01, FR-13): the canvas drawing annotations with different code or order
// than the export, so preview and export disagree; masks drawn under annotations in the preview
// while the export covers them; a magnifier preview showing annotations or unsanitized pixels.
@Suite("Editor canvas matches export (EXP-01)")
struct EditorCanvasRendererTests {
    private static func context(width: Int, height: Int) throws -> CGContext {
        let context = try #require(ChartFixture.context(width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        return context
    }

    private static func maxChannelDifference(_ a: CGImage, _ b: CGImage) throws -> Int {
        let pa = try ContainerInspector.pixels(of: a), pb = try ContainerInspector.pixels(of: b)
        #expect(pa.width == pb.width && pa.height == pb.height)
        var worst = 0
        for y in 0..<pa.height {
            for x in 0..<pa.width {
                let p = pa.pixel(x: x, y: y), q = pb.pixel(x: x, y: y)
                worst = max(
                    worst, abs(Int(p.r) - Int(q.r)), abs(Int(p.g) - Int(q.g)), abs(Int(p.b) - Int(q.b)),
                    abs(Int(p.a) - Int(q.a)))
            }
        }
        return worst
    }

    @Test("Base, annotations, masks, and callouts drawn by the canvas equal the export at scale 1")
    func canvasEqualsExport() async throws {
        let store = ImageStore()
        let decoded = try ImageDecoder.canonicalize(try ChartFixture.geometryChart(width: 96, height: 64))
        let info = await store.insert(decoded, origin: .imported)
        var session = DocumentSession(document: Document(asset: info))
        try session.perform("Annotate") { document in
            document.annotations = [
                Annotation(kind: .rectangle(Rect(x: 8, y: 8, width: 40, height: 24)), style: .default),
                Annotation(
                    kind: .arrow(start: Point(x: 60, y: 50), end: Point(x: 90, y: 10)),
                    style: Annotation.Style(stroke: .yellow, lineWidth: 3, opacity: 0.8)),
                Annotation(
                    kind: .text(Annotation.TextContent(origin: Point(x: 4, y: 36), string: "Olá ☕️", fontSize: 14)),
                    style: Annotation.Style(stroke: .white)),
                Annotation(kind: .step(center: Point(x: 70, y: 40), number: 3), style: .default),
            ]
            document.callouts = [
                Callout(kind: .spotlight(Rect(x: 50, y: 4, width: 30, height: 20), dimOpacity: 0.4))
            ]
            document.obfuscations = [
                CosmeticObfuscation(rect: Rect(x: 0, y: 50, width: 20, height: 14), style: .pixelate(blockSize: 4))
            ]
        }
        // The mask covers part of the rectangle's stroke: the export draws it over annotations.
        try session.addSecureMask(covering: Rect(x: 30, y: 4, width: 12, height: 10))
        let renderer = PrivacyRenderer(store: store)
        let exported = try await renderer.render(session.document, scale: 1)
        let base = try await renderer.renderBase(session.document, scale: 1)

        let context = try Self.context(width: 96, height: 64)
        try EditorCanvasRenderer.draw(session.document, base: base, calloutBase: base, in: context)
        let canvas = try #require(context.makeImage())
        #expect(try Self.maxChannelDifference(canvas, exported) <= 1)
    }

    @Test(
        "Every arrowhead style and a smoothed stroke draw the same pixels on the canvas and in the export",
        arguments: Annotation.ArrowHead.allCases)
    func headStylesMatchExport(head: Annotation.ArrowHead) async throws {
        let store = ImageStore()
        let decoded = try ImageDecoder.canonicalize(try ChartFixture.geometryChart(width: 160, height: 96))
        let info = await store.insert(decoded, origin: .imported)
        var session = DocumentSession(document: Document(asset: info))
        let stroke = StrokeSmoothing.simplify(
            (0...60).map { i in Point(x: 10 + Double(i) * 2, y: 80 - sin(Double(i) / 9) * 20) },
            tolerance: StrokeSmoothing.tolerance)
        let style = Annotation.Style(stroke: .yellow, lineWidth: 3, opacity: 0.8)
        try session.perform("Annotate") { document in
            document.annotations = [
                Annotation(
                    kind: .arrow(start: Point(x: 12, y: 12), end: Point(x: 70, y: 40), head: head), style: style),
                Annotation(
                    kind: .arrow(
                        start: Point(x: 90, y: 50), end: Point(x: 150, y: 50), control: Point(x: 120, y: 5), head: head),
                    style: style),
                Annotation(
                    kind: .freehand(stroke, smoothed: true), style: Annotation.Style(stroke: .red, lineWidth: 4)),
            ]
        }
        let renderer = PrivacyRenderer(store: store)
        let exported = try await renderer.render(session.document, scale: 1)
        let base = try await renderer.renderBase(session.document, scale: 1)
        let context = try Self.context(width: 160, height: 96)
        try EditorCanvasRenderer.draw(session.document, base: base, calloutBase: base, in: context)
        let canvas = try #require(context.makeImage())
        #expect(try Self.maxChannelDifference(canvas, exported) <= 1)
        // Not vacuous: each style paints its own pixels in the export.
        if head != .filled {
            var filled = session.document
            for index in 0..<2 {
                guard case .arrow(let start, let end, let control, _) = filled.annotations[index].kind else { continue }
                filled.annotations[index].kind = .arrow(start: start, end: end, control: control, head: nil)
            }
            let reference = try await renderer.render(filled, scale: 1)
            #expect(try Self.maxChannelDifference(reference, exported) > 64)
        }
    }

    @Test("A magnifier preview enlarges the sanitized base only, never annotations")
    func magnifierShowsBaseOnly() async throws {
        let store = ImageStore()
        let decoded = try ImageDecoder.canonicalize(try ChartFixture.geometryChart(width: 64, height: 64))
        let info = await store.insert(decoded, origin: .imported)
        var session = DocumentSession(document: Document(asset: info))
        try session.perform("Magnify") { document in
            document.annotations = [
                Annotation(
                    kind: .rectangle(Rect(x: 2, y: 2, width: 12, height: 12)),
                    style: Annotation.Style(stroke: .black, fill: .black))
            ]
            document.callouts = [
                Callout(
                    kind: .magnifier(
                        source: Rect(x: 0, y: 0, width: 16, height: 16),
                        destination: Rect(x: 32, y: 32, width: 32, height: 32)))
            ]
        }
        try session.addSecureMask(covering: Rect(x: 0, y: 0, width: 4, height: 4))
        let renderer = PrivacyRenderer(store: store)
        // The export magnifies by re-rendering the base at 2×; the preview enlarges the 1× base
        // without interpolation, so only content (not edge resampling) is compared here.
        let base = try await renderer.renderBase(session.document, scale: 1)
        let context = try Self.context(width: 64, height: 64)
        try EditorCanvasRenderer.draw(session.document, base: base, calloutBase: base, in: context)
        let canvas = try #require(context.makeImage())
        let pixels = try ContainerInspector.pixels(of: canvas)
        // Inside the magnifier, the black annotation is absent and the mask (black, 2×) is present.
        let masked = pixels.pixel(x: 33, y: 33), quadrant = pixels.pixel(x: 50, y: 50)
        #expect(masked.r == 0 && masked.g == 0 && masked.b == 0)
        #expect(ChartFixture.Color(quadrant.r, quadrant.g, quadrant.b) == ChartFixture.quadrantColors[0])
    }

    @Test("Without a current base, masks still draw opaque and magnifiers draw no pixels")
    func noBase() throws {
        let asset = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 16, height: 16), origin: .imported)
        var document = Document(asset: asset)
        document.masks = [
            SecureMask(outputRect: Rect(x: 2, y: 2, width: 4, height: 4), sourceRegions: [:], fill: .black)
        ]
        document.callouts = [
            Callout(
                kind: .magnifier(
                    source: Rect(x: 2, y: 2, width: 4, height: 4), destination: Rect(x: 8, y: 8, width: 8, height: 8)))
        ]
        let context = try Self.context(width: 16, height: 16)
        try EditorCanvasRenderer.draw(document, base: nil, calloutBase: nil, in: context)
        let pixels = try ContainerInspector.pixels(of: try #require(context.makeImage()))
        #expect(pixels.pixel(x: 3, y: 3).a == 255)
        #expect(pixels.pixel(x: 12, y: 12).a == 0)
    }

    @Test("A magnifier preview clips its magnified source to the content rect when cropped (SEC-19)")
    func magnifierClipsSourceToContent() async throws {
        let store = ImageStore()
        let decoded = try ImageDecoder.canonicalize(try ChartFixture.geometryChart(width: 64, height: 64))
        let info = await store.insert(decoded, origin: .imported)
        var session = DocumentSession(document: Document(asset: info))
        try session.perform("Crop and magnify across crop edge") { document in
            // Quadrant 0 (x < 32, y < 32) is cropped out; quadrant 1 (x >= 32, y < 32) and
            // quadrant 3 (x >= 32, y >= 32) stay inside content.
            document.crop = Rect(x: 32, y: 0, width: 32, height: 64)
            document.callouts = [
                Callout(
                    kind: .magnifier(
                        source: Rect(x: 24, y: 8, width: 16, height: 16),
                        destination: Rect(x: 32, y: 32, width: 32, height: 32)))
            ]
        }
        let renderer = PrivacyRenderer(store: store)
        let base = try await renderer.renderBase(session.document, scale: 1)
        let context = try Self.context(width: 64, height: 64)
        try EditorCanvasRenderer.draw(session.document, base: base, calloutBase: base, in: context)
        let canvas = try #require(context.makeImage())
        let pixels = try ContainerInspector.pixels(of: canvas)

        // Right half of destination maps to in-crop quadrant 1; left half maps to cropped-out
        // quadrant 0 and must not pull quadrant 0 pixels into the magnifier.
        let inCrop = pixels.pixel(x: 56, y: 48)
        let croppedOut = pixels.pixel(x: 40, y: 48)
        #expect(ChartFixture.Color(inCrop.r, inCrop.g, inCrop.b) == ChartFixture.quadrantColors[1])
        #expect(ChartFixture.Color(croppedOut.r, croppedOut.g, croppedOut.b) != ChartFixture.quadrantColors[0])
    }

    @Test(
        "Backing cache reuses downscaled image, detects opacity, and invalidates on renderSerial/epoch/clear (H8, RED-03)"
    )
    func backingCacheLifecycleAndPrivacy() throws {
        var cache = EditorCanvasBackingCache()
        let opaqueBase = try ImageDecoder.canonicalize(try ChartFixture.geometryChart(width: 256, height: 128)).image
        let opaqueCheck = cache.isOpaque(opaqueBase, renderSerial: 1, privacyEpoch: 0)
        #expect(opaqueCheck)
        #expect(cache.hasCachedOpacity)

        // Downscaling caches a target-sized backing image and reuses it on repeated draws.
        let target = PixelSize(width: 128, height: 64)
        let first = cache.resolvedImage(
            for: opaqueBase, renderSerial: 1, privacyEpoch: 0, targetPixelSize: target, interpolation: .high)
        #expect(first.image.width == 128 && first.image.height == 64)
        #expect(first.image.alphaInfo == .noneSkipLast)
        #expect(first.interpolation == .low)
        #expect(cache.hasCachedBacking)

        let second = cache.resolvedImage(
            for: opaqueBase, renderSerial: 1, privacyEpoch: 0, targetPixelSize: target, interpolation: .high)
        #expect(second.image === first.image)

        // Advancing renderSerial invalidates both backing and opacity even when privacyEpoch and
        // CGImage address are identical (prevents ABA pointer-reuse cache poisoning on non-privacy edits).
        cache.sync(base: opaqueBase, renderSerial: 2, privacyEpoch: 0)
        #expect(!cache.hasCachedBacking && !cache.hasCachedOpacity)
        let nextSerial = cache.resolvedImage(
            for: opaqueBase, renderSerial: 2, privacyEpoch: 0, targetPixelSize: target, interpolation: .high)
        #expect(nextSerial.image !== first.image)

        // Privacy epoch advance (RED-03) strictly invalidates the cached backing.
        let nextEpoch = cache.resolvedImage(
            for: opaqueBase, renderSerial: 2, privacyEpoch: 1, targetPixelSize: target, interpolation: .high)
        #expect(nextEpoch.image !== nextSerial.image)

        // sync(base: nil, ...) and invalidate() drop retained images immediately.
        cache.sync(base: nil, renderSerial: 3, privacyEpoch: 1)
        #expect(!cache.hasCachedBacking && !cache.hasCachedOpacity)

        // Zoom >= 100% returns base directly without allocating an upscaled bitmap.
        let full = cache.resolvedImage(
            for: opaqueBase, renderSerial: 3, privacyEpoch: 1, targetPixelSize: PixelSize(width: 256, height: 128),
            interpolation: .none)
        #expect(full.image === opaqueBase && full.interpolation == .none && !cache.hasCachedBacking)

        // Translucent images are detected as non-opaque so the checkerboard stays visible.
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(
            CGContext(
                data: nil, width: 65, height: 33, bitsPerComponent: 8, bytesPerRow: 65 * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 33))
        let halfTransparent = try #require(ctx.makeImage())
        let translucentCheck = cache.isOpaque(halfTransparent, renderSerial: 4, privacyEpoch: 2)
        #expect(!translucentCheck)
        let scaledTranslucent = cache.resolvedImage(
            for: halfTransparent, renderSerial: 4, privacyEpoch: 2, targetPixelSize: PixelSize(width: 32, height: 16),
            interpolation: .high)
        #expect(scaledTranslucent.image.alphaInfo == .premultipliedLast)
    }

    @MainActor
    @Test("EditorModel advances renderSerial on non-privacy base and output preview updates (H8)")
    func editorModelRenderSerialAdvances() async {
        let h = EditorHarness()
        await h.settle()
        let initialSerial = h.model.renderSerial
        let initialEpoch = h.model.session.privacyEpoch
        #expect(initialSerial > 0)

        // Non-privacy edit (cosmetic blur) keeps privacyEpoch unchanged but must bump renderSerial.
        h.model.selectTool(.blur)
        h.model.pointerDown(at: Point(x: 10, y: 10))
        h.model.pointerDragged(to: Point(x: 40, y: 40))
        h.model.pointerUp(at: Point(x: 40, y: 40))
        await h.settle()
        #expect(h.model.session.privacyEpoch == initialEpoch)
        #expect(h.model.renderSerial > initialSerial)
    }
}
