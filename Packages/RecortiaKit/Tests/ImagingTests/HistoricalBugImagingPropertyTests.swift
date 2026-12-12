import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

@Suite("Historical bug property tests (Imaging)")
struct HistoricalBugImagingPropertyTests {
    private static func randomInt(_ rng: inout SeededGenerator, in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &rng)
    }

    private static func randomBool(_ rng: inout SeededGenerator) -> Bool {
        (rng.next() & 1) == 1
    }

    private static func validBasePNG() throws -> Data {
        var raw = Data()
        for _ in 0..<4 {
            raw.append(0)
            raw.append(contentsOf: [UInt8](repeating: 180, count: 16))
        }
        let stream = try ContainerCrafting.zlibStream(raw)
        return ContainerCrafting.handcraftedPNG(width: 4, height: 4, bitDepth: 8, colorType: 6, idat: stream)
    }

    private static func makeSRGBImage(
        width: Int, height: Int, rng: inout SeededGenerator, alphaInfo: CGImageAlphaInfo
    ) throws -> CGImage {
        let count = width * height * 4
        var bytes = [UInt8](repeating: 0, count: count)
        for i in stride(from: 0, to: count, by: 4) {
            bytes[i] = rng.byte()
            bytes[i + 1] = rng.byte()
            bytes[i + 2] = rng.byte()
            bytes[i + 3] = alphaInfo == .noneSkipLast ? rng.byte() : 255
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent))
    }

    @Test("RED-01..05: randomized secret-pair invariance under blur, pixelate, erase, magnifier, framing, and crops")
    func randomizedSecretPairRedactionInvariance() async throws {
        var rng = SeededGenerator(seed: 0x05ED_0001)
        for trial in 0..<12 {
            let width = Self.randomInt(&rng, in: 56...112)
            let height = Self.randomInt(&rng, in: 48...96)
            let sx = Self.randomInt(&rng, in: 8...(width / 3))
            let sy = Self.randomInt(&rng, in: 8...(height / 3))
            let sw = Self.randomInt(&rng, in: 12...(width - sx - 8))
            let sh = Self.randomInt(&rng, in: 10...(height - sy - 8))
            let secret = FixtureRect(x: sx, y: sy, width: sw, height: sh)
            let translucent = Self.randomBool(&rng)

            let pair = try SecretPairFixture.make(
                width: width, height: height, secret: secret, seed: UInt64(trial + 100),
                translucentBackground: translucent)
            let harness = ImagingHarness()
            let assetA = try await harness.add(pair.a)
            let assetB = try await harness.add(pair.b)

            let effectKind = trial % 3
            let effectStyle: CosmeticObfuscation.Style =
                switch effectKind {
                case 0: .blur(radius: Double(Self.randomInt(&rng, in: 2...6)))
                case 1: .pixelate(blockSize: Double(Self.randomInt(&rng, in: 3...7)))
                default: .erase
                }
            let maskFill = RGBA(r: rng.byte(), g: rng.byte(), b: rng.byte(), a: 255)
            let useFraming = Self.randomBool(&rng)
            let useMagnifier = Self.randomBool(&rng)
            let useCrop = Self.randomBool(&rng)
            let cropRect = Rect<DocumentSpace>(
                x: Double(max(0, sx - 6)),
                y: Double(max(0, sy - 6)),
                width: Double(min(width - max(0, sx - 6), sw + 12)),
                height: Double(min(height - max(0, sy - 6), sh + 12)))
            let magDest = Rect<DocumentSpace>(x: 4, y: 4, width: 24, height: 20)
            let magSrc = Rect<DocumentSpace>(
                x: Double(max(0, sx - 4)), y: Double(max(0, sy - 4)), width: Double(sw + 4), height: Double(sh + 4))
            let presentation =
                useFraming
                ? Presentation(
                    background: .solid(RGBA(r: 25, g: 45, b: 85, a: 255)),
                    padding: 8,
                    cornerRadius: 6,
                    border: Presentation.Border(width: 2, color: .white),
                    watermark: Presentation.Watermark(text: "RECORTIA-TEST", position: .bottomRight, opacity: 0.7))
                : .plain
            let strokeColor = RGBA(r: 220, g: 40, b: 40, a: 255)
            let hStart = Point<DocumentSpace>(x: Double(sx), y: Double(sy))
            let hEnd = Point<DocumentSpace>(x: Double(sx + sw), y: Double(sy + sh))

            func buildSession(_ asset: ImageAssetInfo) throws -> DocumentSession {
                var doc = Document(asset: asset)
                doc.obfuscations = [
                    CosmeticObfuscation(
                        rect: Rect(
                            x: Double(max(0, sx - 5)),
                            y: Double(max(0, sy - 5)),
                            width: Double(min(width - max(0, sx - 5), sw + 10)),
                            height: Double(min(height - max(0, sy - 5), sh + 10))),
                        style: effectStyle)
                ]
                doc.annotations = [
                    Annotation(kind: .highlighter([hStart, hEnd]), style: .highlighter),
                    Annotation(
                        kind: .rectangle(Rect(x: 2, y: 2, width: 10, height: 10)),
                        style: Annotation.Style(stroke: strokeColor, lineWidth: 2)),
                ]
                if useMagnifier {
                    doc.callouts = [Callout(kind: .magnifier(source: magSrc, destination: magDest))]
                }
                if useCrop { doc.crop = cropRect }
                doc.presentation = presentation
                var session = DocumentSession(document: doc)
                try session.addSecureMask(covering: secret.documentRect, fill: maskFill)
                return session
            }

            let sessionA = try buildSession(assetA)
            let sessionB = try buildSession(assetB)

            // Base render invariance.
            let baseA = try await harness.renderer.renderBase(sessionA.document, scale: 1)
            let baseB = try await harness.renderer.renderBase(sessionB.document, scale: 1)
            #expect(try pixels(baseA).bytes == pixels(baseB).bytes, "trial \(trial): renderBase leaked secret pixels")

            // Full export byte-identity across PNG and JPEG.
            let format: ExportFormat = trial % 4 == 3 ? .jpeg(quality: 0.9) : .png
            let snapA = try await harness.export(sessionA, ExportOptions(format: format, scale: 1))
            let snapB = try await harness.export(sessionB, ExportOptions(format: format, scale: 1))
            #expect(snapA.bytes == snapB.bytes, "trial \(trial): export bytes leaked secret pixels")
            #expect(try decoded(snapA).bytes == decoded(snapB).bytes)
        }
    }

    @Test("Indexed PNG keeps repeated UI bands compact", arguments: [1, 2, 8])
    func compactPalettePNG(colors: Int) throws {
        let width = 1440
        let height = 900
        var pixels = Data()
        for y in 0..<height {
            pixels.append(Data(repeating: UInt8(y / 25 % colors), count: width * 4))
        }
        let png = try #require(
            DirectPNGEncoder.encodeOpaqueRGBX(pixels, width: width, height: height, bytesPerRow: width * 4))
        #expect(png[25] == 3)
        if ProcessInfo.processInfo.environment["RECORTIA_LIBRARY_BENCH"] == "1" {
            let clock = ContinuousClock()
            var samples: [Duration] = []
            for _ in 0..<9 {
                samples.append(
                    clock.measure {
                        _ = DirectPNGEncoder.encodeOpaqueRGBX(
                            pixels, width: width, height: height, bytesPerRow: width * 4)
                    })
            }
            print("Palette \(colors): \(png.count) bytes, median \(samples.sorted()[4])")
        }
        #expect(png.count < (colors == 1 ? 400 : colors == 2 ? 1000 : 2500))
    }

    @Test(
        "Indexed rows round-trip across strip boundaries with byte padding",
        arguments: [1, 2, 3, 4, 5, 16, 17, 256, 257])
    func packedPaletteRows(colors: Int) throws {
        for width in [17, 63, 128, 259] {
            let height = 131
            var rgbx = [UInt8]()
            for y in 0..<height {
                for x in 0..<width {
                    let index = (y / 2 * ((width + 15) / 16) + x / 16) % colors
                    rgbx += [UInt8(truncatingIfNeeded: index &* 71), UInt8(index >> 8), 27, 255]
                }
            }
            let png = try #require(
                DirectPNGEncoder.encodeOpaqueRGBX(Data(rgbx), width: width, height: height, bytesPerRow: width * 4))
            let decoded = try ImageDecoder.decode(png)
            #expect(try pixels(decoded.image).bytes == rgbx)
            if colors == 257, width >= 128 {
                #expect(png[25] == 2)
            } else if colors <= 16 {
                #expect(png[25] == 3)
                #expect(png[24] == (colors <= 2 ? 1 : colors <= 4 ? 2 : 4))
            }
        }
    }

    @Test("DirectPNGEncoder: randomized opaque palette and RGB24 round-trips match source pixels")
    func directPNGEncoderRandomizedRoundTrips() throws {
        var rng = SeededGenerator(seed: 0xD12E_0002)
        for trial in 0..<20 {
            let w = Self.randomInt(&rng, in: 8...72)
            let h = Self.randomInt(&rng, in: 8...64)
            let useFewColors = trial % 2 == 0
            var palette: [(UInt8, UInt8, UInt8)] = []
            if useFewColors {
                for _ in 0..<Self.randomInt(&rng, in: 2...16) {
                    palette.append((rng.byte(), rng.byte(), rng.byte()))
                }
            }
            var rgbx = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    if useFewColors {
                        let c = palette[Self.randomInt(&rng, in: 0...(palette.count - 1))]
                        rgbx[i] = c.0
                        rgbx[i + 1] = c.1
                        rgbx[i + 2] = c.2
                    } else {
                        rgbx[i] = rng.byte()
                        rgbx[i + 1] = rng.byte()
                        rgbx[i + 2] = rng.byte()
                    }
                    rgbx[i + 3] = 255
                }
            }
            let encoded = try #require(
                DirectPNGEncoder.encodeOpaqueRGBX(Data(rgbx), width: w, height: h, bytesPerRow: w * 4))
            let decoded = try ImageDecoder.decode(encoded)
            #expect(decoded.pixelSize == PixelSize(width: w, height: h))
            let outBytes = try pixels(decoded.image).bytes
            #expect(outBytes == rgbx, "trial \(trial): DirectPNGEncoder altered pixel bytes")
        }
    }

    @Test(
        "PNG container fuzzer (SEC-02/SEC-16/SEC-38): malformed chunks, trailing IEND bytes, >1024 ancillary, truncation"
    )
    func pngContainerFuzzer() throws {
        var rng = SeededGenerator(seed: 0x9F16_0003)
        let base = try Self.validBasePNG()
        let control = try ImageDecoder.decode(base)

        // 1. Trailing garbage after valid zero-length IEND must be truncated before ImageIO and still decode cleanly.
        for _ in 0..<30 {
            let garbageCount = Self.randomInt(&rng, in: 1...256)
            var withTrailing = base
            withTrailing.append(contentsOf: (0..<garbageCount).map { _ in rng.byte() })
            let layout = try DecodePNGStructure.layout(withTrailing)
            #expect(layout.endOffset == base.count)
            let decodable = DecodePNGStructure.decodableBytes(withTrailing, layout: layout)
            #expect(decodable == base)
            let decoded = try ImageDecoder.decode(withTrailing)
            #expect(decoded.pixelSize == control.pixelSize)
        }

        // 2. Non-zero IEND payload must fail closed.
        var nonZeroIEND = Data(base.dropLast(12))
        nonZeroIEND.append(contentsOf: ContainerCrafting.pngChunk("IEND", [0x00]))
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(nonZeroIEND) }

        // 3. Unknown critical chunks must fail closed; unknown ancillary chunks must be withheld.
        let idatPayload = try ContainerCrafting.zlibStream(Data(repeating: 0, count: 4 * 17))
        for _ in 0..<25 {
            let criticalTag =
                String(
                    bytes: [
                        UInt8(Self.randomInt(&rng, in: 65...90)),
                        UInt8(Self.randomInt(&rng, in: 65...90)),
                        UInt8(Self.randomInt(&rng, in: 65...90)),
                        UInt8(Self.randomInt(&rng, in: 65...90)),
                    ], encoding: .ascii) ?? "ABCD"
            if !["IHDR", "PLTE", "IDAT", "IEND"].contains(criticalTag) {
                let withCritical =
                    ContainerCrafting.pngSignature
                    + ContainerCrafting.pngChunk(
                        "IHDR",
                        ContainerCrafting.bigEndian32(4) + ContainerCrafting.bigEndian32(4) + [8, 6, 0, 0, 0])
                    + ContainerCrafting.pngChunk(criticalTag, [1, 2, 3])
                    + ContainerCrafting.pngChunk("IDAT", idatPayload)
                    + ContainerCrafting.pngChunk("IEND", [])
                #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(Data(withCritical)) }
            }
        }

        // 4. >1024 non-IDAT chunks must fail closed before ImageIO.
        var flood = ContainerCrafting.pngSignature
        flood += ContainerCrafting.pngChunk(
            "IHDR", ContainerCrafting.bigEndian32(4) + ContainerCrafting.bigEndian32(4) + [8, 6, 0, 0, 0])
        let textChunk = ContainerCrafting.pngChunk("tEXt", Array("k\0v".utf8))
        for _ in 0..<(DecodePNGStructure.maxNonImageDataChunks + 1) {
            flood += textChunk
        }
        flood += ContainerCrafting.pngChunk("IDAT", idatPayload)
        flood += ContainerCrafting.pngChunk("IEND", [])
        #expect(throws: ImportError.corrupt) { try DecodePNGStructure.layout(Data(flood)) }

        // 5. Random truncations and single-byte mutations never crash and fail with ImportError.
        let baseBytes = [UInt8](base)
        for _ in 0..<100 {
            if Self.randomBool(&rng) {
                let cut = Self.randomInt(&rng, in: 0...(baseBytes.count - 1))
                #expect(throws: ImportError.self) { try ImageDecoder.decode(Data(baseBytes[..<cut])) }
            } else {
                var mutated = baseBytes
                let pos = Self.randomInt(&rng, in: 8...(mutated.count - 13))
                mutated[pos] ^= UInt8(Self.randomInt(&rng, in: 1...255))
                #expect(throws: ImportError.self) { try ImageDecoder.decode(Data(mutated)) }
            }
        }

        // 6. Oversized dimensions in IHDR fail before decoding pixels (SEC-16).
        let hugeArea = ContainerCrafting.handcraftedPNG(
            width: 40_000_001, height: 1, bitDepth: 1, colorType: 0, idat: [])
        #expect(throws: ImportError.tooManyPixels) { try ImageDecoder.decode(hugeArea) }
        let wideSide = ContainerCrafting.handcraftedPNG(width: 32_769, height: 1, bitDepth: 1, colorType: 0, idat: [])
        #expect(throws: ImportError.invalidDimensions) { try ImageDecoder.decode(wideSide) }
    }

    @Test("JPEG container fuzzer: truncated, multi-SOFn, scan-before-SOFn, and >128 scans fail closed")
    func jpegContainerFuzzer() throws {
        var rng = SeededGenerator(seed: 0x09E6_0004)
        let img = try Self.makeSRGBImage(width: 8, height: 8, rng: &rng, alphaInfo: .premultipliedLast)
        let validJPEG = try ContainerCrafting.jpegData(img)
        let validBytes = [UInt8](validJPEG)

        // Random truncations before first scan or marker corruption throw ImportError.
        for _ in 0..<60 {
            let cut = Self.randomInt(&rng, in: 0...min(20, validBytes.count - 1))
            #expect(throws: ImportError.self) { try ImageDecoder.decode(Data(validBytes[..<cut])) }
        }

        // Scan (SOS 0xFF 0xDA) before any SOFn frame fails closed.
        let scanBeforeFrame = Data([0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x02, 0xFF, 0xD9])
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(scanBeforeFrame) }

        // Second SOFn segment fails closed.
        let sof0: [UInt8] = [0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x11, 0x00]
        let sos: [UInt8] = [0xFF, 0xDA, 0x00, 0x06, 0x01, 0x01, 0x00, 0x00, 0x00]
        let doubleSOF = Data([0xFF, 0xD8] + sof0 + sof0 + sos + [0x00, 0xFF, 0xD9])
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(doubleSOF) }

        // > 128 SOS scans fail closed.
        var manyScans: [UInt8] = [0xFF, 0xD8] + sof0
        for _ in 0...DecodeJPEGStructure.maxScans {
            manyScans += sos
            manyScans.append(0x00)
        }
        manyScans += [0xFF, 0xD9]
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(Data(manyScans)) }
    }

    @Test("QRPayloadClassifier (SEC-10): rejects userinfo, non-ASCII/percent hosts, whitespace, and non-UTF8")
    func qrPayloadClassifierURLFuzzing() {
        var rng = SeededGenerator(seed: 0x05EC_0010)
        let asciiHosts = ["example.com", "recortia.dev", "sub.domain.org"]
        let hostileHosts = ["trusted.com%40evil.com", "%D0%B0pple.com", "аpple.com", "ex%61mple.com"]
        let userInfos = ["user@", "user:pass@", "@", "trusted.com@"]

        for i in 0..<240 {
            let bucket = i % 6
            switch bucket {
            case 0:
                let host = asciiHosts[Self.randomInt(&rng, in: 0...(asciiHosts.count - 1))]
                let payload = "https://\(host)/p/\(i)"
                let classified = QRPayloadClassifier.classify(Data(payload.utf8))
                if case .webURL(let url) = classified.kind {
                    #expect(url.absoluteString == payload)
                } else {
                    Issue.record("expected webURL for \(payload)")
                }
            case 1:
                let host = hostileHosts[Self.randomInt(&rng, in: 0...(hostileHosts.count - 1))]
                let classified = QRPayloadClassifier.classify(Data("https://\(host)/x".utf8))
                if case .webURL = classified.kind {
                    Issue.record("hostile host classified as webURL: \(host)")
                }
            case 2:
                let ui = userInfos[Self.randomInt(&rng, in: 0...(userInfos.count - 1))]
                let classified = QRPayloadClassifier.classify(Data("https://\(ui)example.com/x".utf8))
                if case .webURL = classified.kind {
                    Issue.record("userinfo classified as webURL: \(ui)")
                }
            case 3:
                let ws = [" ", "\n", "\t", "\r", "\u{0007}"][Self.randomInt(&rng, in: 0...4)]
                let classified = QRPayloadClassifier.classify(Data("https://example.com/\(ws)bad".utf8))
                if case .webURL = classified.kind {
                    Issue.record("whitespace/control classified as webURL")
                }
            case 4:
                let payment = ["bitcoin:1BoatSLRHtKNngkdXEeobR76b53LETtpyT", "000201010212"][
                    rng.next() % 2 == 0 ? 0 : 1]
                #expect(QRPayloadClassifier.classify(Data(payment.utf8)).kind == .payment)
            default:
                let invalidUTF8 = Data([0xFF, 0xC3, 0x28, rng.byte()])
                #expect(QRPayloadClassifier.classify(invalidUTF8).kind == .binary)
            }
        }
    }

    @Test("RenderRaster / EdgeRuler / AutoCrop (SEC-34): off-origin subimages and RGBX alpha normalization")
    func subimageCropAndRGBXProperties() throws {
        var rng = SeededGenerator(seed: 0x05EC_0034)
        for trial in 0..<30 {
            let pw = Self.randomInt(&rng, in: 80...120)
            let ph = Self.randomInt(&rng, in: 70...110)
            var parentRaster = try RenderRaster(width: pw, height: ph)
            // Paint uniform white parent with a distinct colored region inside the crop target.
            parentRaster.fill(parentRaster.bounds, with: .white)
            let cx = Self.randomInt(&rng, in: 10...30)
            let cy = Self.randomInt(&rng, in: 10...25)
            let cw = Self.randomInt(&rng, in: 36...50)
            let ch = Self.randomInt(&rng, in: 32...48)
            // Draw a colored box inside the crop with uniform white margins around it.
            let boxX = cx + 8
            let boxY = cy + 6
            let boxW = cw - 16
            let boxH = ch - 12
            parentRaster.fill(
                PixelRect(x: boxX, y: boxY, width: boxW, height: boxH),
                with: RGBA(r: 20, g: 120, b: 220, a: 255))
            // Also plant a contrasting block at parent (0, 0) to catch parent-origin read bugs!
            parentRaster.fill(PixelRect(x: 0, y: 0, width: 10, height: 10), with: .red)

            let parentImage = try #require(parentRaster.makeImage())
            let subimage = try #require(parentImage.cropping(to: CGRect(x: cx, y: cy, width: cw, height: ch)))

            // Materialize independently via CGContext draw as ground truth.
            let materialized = try RenderRaster(image: subimage)
            let ownedImage = try #require(materialized.makeImage())

            // EdgeRuler on subimage must match ownedImage identically.
            let mSub = EdgeRuler.measure(in: subimage, atX: cw / 2, y: ch / 2)
            let mOwned = EdgeRuler.measure(in: ownedImage, atX: cw / 2, y: ch / 2)
            #expect(mSub == mOwned, "trial \(trial): EdgeRuler diverged on subimage")
            #expect(mSub?.horizontalSpan == boxW && mSub?.verticalSpan == boxH)

            // AutoCrop on subimage must match ownedImage identically.
            let cropSub = AutoCrop.trimmedRect(of: subimage)
            let cropOwned = AutoCrop.trimmedRect(of: ownedImage)
            #expect(cropSub == cropOwned, "trial \(trial): AutoCrop diverged on subimage")
            #expect(cropSub == PixelRect(x: 8, y: 6, width: boxW, height: boxH))

            // RGBX (noneSkipLast) fast copy forces alpha = 255 on every pixel.
            let rgbxImage = try Self.makeSRGBImage(width: 21, height: 13, rng: &rng, alphaInfo: .noneSkipLast)
            let rgbxRaster = try RenderRaster(image: rgbxImage)
            for i in stride(from: 3, to: rgbxRaster.bytes.count, by: 4) {
                #expect(rgbxRaster.bytes[i] == 255, "trial \(trial): RGBX alpha was not forced opaque")
            }
        }
    }

    @Test("ScrollStitcher: randomized vertical and horizontal strip-stitching preserves exact alignment")
    func scrollStitcherRandomizedVerticalAndHorizontal() throws {
        var rng = SeededGenerator(seed: 0x5C20_0005)
        for trial in 0..<2 {
            let direction: ScrollCaptureDirection = trial == 0 ? .vertical : .horizontal
            let fixture = ScrollPageFixture(
                seed: UInt64(200 + trial),
                kind: .text,
                width: 140,
                viewportHeight: 200,
                headerHeight: 24,
                footerHeight: 16,
                pageHeight: 520,
                animated: false,
                noisy: false)

            var offsets = [0]
            var current = 0
            for _ in 0..<5 {
                let step = Self.randomInt(&rng, in: 24...64)
                let next = min(fixture.maxOffset, current + step)
                if next > current {
                    offsets.append(next)
                    current = next
                }
            }

            var stitcher = ScrollStitcher(limits: .default, direction: direction)
            let log = ScrollHarness.run(
                fixture, frames: ScrollHarness.script(fixture, offsets: offsets), stitcher: &stitcher)
            #expect(log.falseAccepts.isEmpty, "trial \(trial) false accepts: \(log.falseAccepts)")
            #expect(log.pauses.isEmpty, "trial \(trial) unexpected pauses: \(log.pauses)")

            let output = try #require(ScrollHarness.rgba(try stitcher.assemble()))
            let expected =
                direction == .horizontal
                ? fixture.expectedHorizontalOutput(lastOffset: current)
                : fixture.expectedOutput(lastOffset: current)
            let mismatches =
                direction == .horizontal
                ? ScrollHarness.mismatchedColumns(output: output, expected: expected, fixture: fixture, noise: 0)
                : ScrollHarness.mismatchedRows(output: output, expected: expected, fixture: fixture, noise: 0)
            #expect(mismatches.isEmpty, "trial \(trial) \(direction) mismatched strips: \(mismatches)")

            // End-of-page detection after 3 consecutive stationary frames.
            for idx in 0..<3 {
                let frame = try #require(
                    direction == .horizontal
                        ? fixture.horizontalFrame(offset: current, index: 100 + idx)
                        : fixture.frame(offset: current, index: 100 + idx))
                let res = stitcher.append(frame, elapsed: .seconds(1 + idx))
                #expect(res == .stationary)
            }
            #expect(stitcher.endOfPageDetected)
        }
    }

    @Test("SensitiveTextMatcher (regex): randomized emails, phones, git remotes, and long-line window boundaries")
    func sensitiveTextMatcherRegexFuzzer() throws {
        var rng = SeededGenerator(seed: 0x5E45_0006)
        let matcher = try SensitiveTextMatcher.shared.get()
        let locals = ["alice.smith", "ops!night", "billing+2026", "user_99"]
        let domains = ["example.com", "corp.co.uk", "mail.example.org"]
        let phones = [
            "+1 (415) 555-0192", "(11) 98765-4321", "+55 11 91234-5678", "415-555-0142",
            "٠١٢٣٤٥٦٧٨٩",
        ]

        for trial in 0..<80 {
            let local = locals[Self.randomInt(&rng, in: 0...(locals.count - 1))]
            let domain = domains[Self.randomInt(&rng, in: 0...(domains.count - 1))]
            let email = "\(local)@\(domain)"
            let phone = phones[Self.randomInt(&rng, in: 0...(phones.count - 1))]
            let gitRemote = "git@github.com:org/repo\(trial).git"

            let padCount =
                (trial % 4 == 0) ? (SensitiveTextMatcher.windowLength - SensitiveTextMatcher.windowOverlap - 6) : 12
            let pad = String(repeating: "a ", count: padCount / 2)
            let line = "\(pad)\(email) and \(phone) beside \(gitRemote)"
            let nsLine = line as NSString

            let matches = matcher.matches(in: line)
            // No overlaps and valid composed-character UTF-16 ranges.
            var lastEnd = 0
            for m in matches {
                #expect(m.range.location >= lastEnd)
                #expect(NSMaxRange(m.range) <= nsLine.length)
                #expect(nsLine.rangeOfComposedCharacterSequences(for: m.range) == m.range)
                lastEnd = NSMaxRange(m.range)
            }

            let matchedStrings = matches.map { nsLine.substring(with: $0.range) }
            #expect(matchedStrings.contains(email), "trial \(trial): missed email \(email)")
            #expect(
                !matchedStrings.contains(where: { $0.contains("github.com:org") }), "trial \(trial): matched git remote"
            )
            if phone != "٠١٢٣٤٥٦٧٨٩" {
                #expect(matches.contains(where: { $0.kind == .phone }), "trial \(trial): missed phone \(phone)")
            }
        }
    }

    @Test("ExportContainerFilter.heic (SEC-47): seeded dimg tile-graph & ISO box-count fuzzer fails closed")
    func heicDimgGraphAndBoxFuzzer() throws {
        var rng = SeededGenerator(seed: 0x05EC_0047)
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let size = UInt32(8 + payload.count)
            return [
                UInt8((size >> 24) & 0xFF), UInt8((size >> 16) & 0xFF), UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF),
            ] + Array(type.utf8) + payload
        }
        for _ in 0..<60 {
            let tileCount = Self.randomInt(&rng, in: 1...6)
            var entries: [UInt8] = []
            entries.append(contentsOf: box("infe", [2, 0, 0, 0, 0, 1, 0, 0] + Array("grid".utf8) + [0]))
            for t in 2...(tileCount + 1) {
                entries.append(
                    contentsOf: box(
                        "infe", [2, 0, 0, 0, UInt8(t >> 8), UInt8(t & 0xFF), 0, 0] + Array("hvc1".utf8) + [0]))
            }
            var targets: [UInt8] = []
            for t in 2...(tileCount + 1) { targets.append(contentsOf: [UInt8(t >> 8), UInt8(t & 0xFF)]) }

            let corruptKind = Self.randomInt(&rng, in: 0...3)
            var mutatedTargets = targets
            switch corruptKind {
            case 0:
                // Self-reference to primary grid item ID 1.
                mutatedTargets[0] = 0
                mutatedTargets[1] = 1
            case 1 where tileCount >= 2:
                // Duplicate first tile ID cleanly replacing second tile ID.
                mutatedTargets[2] = mutatedTargets[0]
                mutatedTargets[3] = mutatedTargets[1]
            case 2:
                // Unknown target item ID.
                mutatedTargets[0] = 0x7F
                mutatedTargets[1] = 0xFF
            default:
                // Extra trailing garbage target byte.
                mutatedTargets.append(0x00)
            }

            func buildHEIC(dimgBytes: [UInt8], count: Int) -> Data {
                let iinf = box(
                    "iinf", [0, 0, 0, 0, UInt8((tileCount + 1) >> 8), UInt8((tileCount + 1) & 0xFF)] + entries)
                let dimg = box("dimg", [0, 1, UInt8(count >> 8), UInt8(count & 0xFF)] + dimgBytes)
                let iref = box("iref", [0, 0, 0, 0] + dimg)
                let meta = box(
                    "meta",
                    [0, 0, 0, 0] + iinf + box("pitm", [0, 0, 0, 0, 0, 1]) + iref + box("iprp", box("ipco", [])))
                return Data(
                    box("ftyp", Array("heic".utf8) + [0, 0, 0, 0] + Array("mif1heic".utf8)) + meta + box("mdat", []))
            }

            // Valid control passes.
            _ = try ExportContainerFilter.heic(buildHEIC(dimgBytes: targets, count: tileCount))
            // Mutated graph always fails closed.
            #expect(throws: ExportError.encodingFailed) {
                try ExportContainerFilter.heic(buildHEIC(dimgBytes: mutatedTargets, count: tileCount))
            }
        }
    }
}
