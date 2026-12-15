import CoreGraphics
import CryptoKit
import Domain
import Foundation
import Imaging
import RecortiaFixtures
import Testing

@Suite("Scrunny parity imaging & RED-01 tests")
struct ScrunnyParityImagingTests {
    private func insertImage(_ cgImage: CGImage, into store: ImageStore) async -> ImageAssetInfo {
        await store.insert(DecodedImage(image: cgImage), origin: .imported)
    }

    @Test("RED-01: Carousel slices (2, 3, 4) are pixel-contiguous and independent of pixels under a secure mask")
    func carouselSlicesRedactionIndependence() async throws {
        let secret = FixtureRect(x: 30, y: 20, width: 120, height: 60)
        let pair = try SecretPairFixture.make(width: 201, height: 120, secret: secret, seed: 42)
        let storeA = ImageStore()
        let storeB = ImageStore()
        let infoA = await insertImage(pair.a, into: storeA)
        let infoB = await insertImage(pair.b, into: storeB)

        var docA = Document(asset: infoA)
        var docB = Document(asset: infoB)
        let maskRect = Rect<DocumentSpace>(x: 30, y: 20, width: 120, height: 60)
        let maskPix = PixelRect(x: 30, y: 20, width: 120, height: 60)
        docA.masks = [SecureMask(outputRect: maskRect, sourceRegions: [infoA.id: [maskPix]], fill: .black)]
        docB.masks = [SecureMask(outputRect: maskRect, sourceRegions: [infoB.id: [maskPix]], fill: .black)]
        docA.presentation = Presentation(
            background: .solid(RGBA(r: 50, g: 60, b: 70)), padding: 16, cornerRadius: 10, aspect: .landscape4x3)
        docB.presentation = docA.presentation

        let pipeA = ExportPipeline(renderer: PrivacyRenderer(store: storeA))
        let pipeB = ExportPipeline(renderer: PrivacyRenderer(store: storeB))
        let options = ExportOptions(format: .png, scale: 1)
        let date = Date(timeIntervalSince1970: 1_764_691_200)

        for count in 2...4 {
            let slicesA = try await pipeA.carouselSnapshots(
                of: DocumentSession(document: docA), sliceCount: count, options: options, date: date)
            let slicesB = try await pipeB.carouselSnapshots(
                of: DocumentSession(document: docB), sliceCount: count, options: options, date: date)
            #expect(slicesA.count == count)
            #expect(slicesB.count == count)
            let fullWidth = docA.outputPixelSize(exportScale: 1).width
            #expect(slicesA.reduce(0) { $0 + $1.pixelSize.width } == fullWidth)
            for (index, (a, b)) in zip(slicesA, slicesB).enumerated() {
                #expect(a.suggestedFilename.hasSuffix("-\(index + 1).png"))
                #expect(SHA256.hash(data: a.bytes) == SHA256.hash(data: b.bytes))
            }
            // Adversarial Finding #1 regression: slices 1..N must carry distinct columns, never duplicate slice 1.
            if count == 3 {
                #expect(SHA256.hash(data: slicesA[0].bytes) != SHA256.hash(data: slicesA[1].bytes))
                #expect(SHA256.hash(data: slicesA[1].bytes) != SHA256.hash(data: slicesA[2].bytes))
            }
        }
    }

    @Test(
        "RED-01: Custom image background + bleed placement is redaction-independent and fails closed if asset is missing"
    )
    func customImageBackgroundAndBleed() async throws {
        let secret = FixtureRect(x: 20, y: 20, width: 100, height: 50)
        let pair = try SecretPairFixture.make(width: 180, height: 100, secret: secret, seed: 99)
        let bgFixture = try SecretPairFixture.make(
            width: 64, height: 64, secret: FixtureRect(x: 0, y: 0, width: 10, height: 10), seed: 7)

        let storeA = ImageStore()
        let storeB = ImageStore()
        let infoA = await insertImage(pair.a, into: storeA)
        let infoB = await insertImage(pair.b, into: storeB)
        let bgA = await insertImage(bgFixture.a, into: storeA)
        let bgB = await insertImage(bgFixture.a, into: storeB)

        var docA = Document(asset: infoA)
        var docB = Document(asset: infoB)
        docA.assets[bgA.id] = bgA
        docB.assets[bgB.id] = bgB
        let maskRect = Rect<DocumentSpace>(x: 20, y: 20, width: 100, height: 50)
        let maskPix = PixelRect(x: 20, y: 20, width: 100, height: 50)
        docA.masks = [SecureMask(outputRect: maskRect, sourceRegions: [infoA.id: [maskPix]], fill: .black)]
        docB.masks = [SecureMask(outputRect: maskRect, sourceRegions: [infoB.id: [maskPix]], fill: .black)]
        docA.presentation = Presentation(
            background: .image(bgA.id), padding: 24, cornerRadius: 12, aspect: .landscape4x3,
            placement: FramingPlacement.Preset.bleedRight.placement)
        docB.presentation = Presentation(
            background: .image(bgB.id), padding: 24, cornerRadius: 12, aspect: .landscape4x3,
            placement: FramingPlacement.Preset.bleedRight.placement)

        let pipeA = ExportPipeline(renderer: PrivacyRenderer(store: storeA))
        let pipeB = ExportPipeline(renderer: PrivacyRenderer(store: storeB))
        let date = Date(timeIntervalSince1970: 1_764_691_200)
        let snapA = try await pipeA.snapshot(
            of: DocumentSession(document: docA), options: ExportOptions(format: .png, scale: 1), date: date)
        let snapB = try await pipeB.snapshot(
            of: DocumentSession(document: docB), options: ExportOptions(format: .png, scale: 1), date: date)
        #expect(snapA.pixelSize.width > 0 && snapA.pixelSize.height > 0)
        #expect(SHA256.hash(data: snapA.bytes) == SHA256.hash(data: snapB.bytes))

        // Adversarial Finding #2 regression: renderBase ignores presentation and must succeed with `.image` background,
        // including when obfuscations bypass `fastSingleIdentityRenderBase` into `sanitizedLayerImages`.
        let baseImg = try await PrivacyRenderer(store: storeA).renderBase(docA, scale: 1)
        #expect(baseImg.width == 180 && baseImg.height == 100)
        var docBlurred = docA
        docBlurred.obfuscations = [
            CosmeticObfuscation(rect: Rect(x: 10, y: 10, width: 30, height: 20), style: .blur(radius: 6))
        ]
        let blurredBaseImg = try await PrivacyRenderer(store: storeA).renderBase(docBlurred, scale: 1)
        #expect(blurredBaseImg.width == 180 && blurredBaseImg.height == 100)

        // Missing background image asset must fail closed with RenderError.missingPixels.
        var brokenDoc = docA
        brokenDoc.presentation.background = Presentation.Background.image(AssetID())
        do throws(ExportError) {
            _ = try await pipeA.snapshot(
                of: DocumentSession(document: brokenDoc), options: ExportOptions(format: .png, scale: 1), date: date)
            Issue.record("Expected missing background image asset to fail closed")
        } catch {
            #expect(error == .render(.missingPixels))
        }
    }
}
