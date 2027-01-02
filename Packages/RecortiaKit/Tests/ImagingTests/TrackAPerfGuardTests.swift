import CoreGraphics
import Domain
import Foundation
import ImageIO
import RecortiaFixtures
import Testing
import UniformTypeIdentifiers

@testable import Imaging

@Suite("Track A performance & bit-exactness guards")
struct TrackAPerfGuardTests {
    private static func zlibCompress(_ raw: Data) throws -> [UInt8] {
        try ContainerCrafting.zlibStream(raw)
    }

    private static func makePNG(
        width: Int, height: Int, colorType: UInt8, palette: [UInt8]? = nil, includeSRGB: Bool = true,
        filteredRows: [UInt8]
    ) throws -> Data {
        var bytes = ContainerCrafting.pngSignature
        bytes += ContainerCrafting.pngChunk(
            "IHDR",
            ContainerCrafting.bigEndian32(UInt32(width)) + ContainerCrafting.bigEndian32(UInt32(height))
                + [8, colorType, 0, 0, 0])
        if includeSRGB {
            bytes += ContainerCrafting.pngChunk("sRGB", [0])
        }
        if let palette {
            bytes += ContainerCrafting.pngChunk("PLTE", palette)
        }
        let compressed = try zlibCompress(Data(filteredRows))
        let mid = compressed.count / 2
        bytes += ContainerCrafting.pngChunk("IDAT", Array(compressed[..<mid]))
        bytes += ContainerCrafting.pngChunk("IDAT", Array(compressed[mid...]))
        bytes += ContainerCrafting.pngChunk("IEND", [])
        return Data(bytes)
    }

    /// Reference ImageIO + canonicalize path (the fallback path when direct decode is bypassed).
    private static func imageIOCanonicalPixels(_ png: Data) throws -> [UInt8] {
        let layout = try DecodePNGStructure.layout(png)
        try DecodePNGStructure.verifyImageData(png, layout: layout)
        let decodable = DecodePNGStructure.decodableBytes(png, layout: layout)
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        let source = try #require(CGImageSourceCreateWithData(decodable as CFData, noCache))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, noCache))
        let canonical = try ImageDecoder.canonicalize(image)
        let decoded = try pixels(canonical.image)
        return decoded.bytes
    }

    private static func filterRows(raw: [UInt8], width: Int, height: Int, bpp: Int) -> [UInt8] {
        let rowBytes = width * bpp
        var out: [UInt8] = []
        out.reserveCapacity(height * (1 + rowBytes))
        let zeroRow = [UInt8](repeating: 0, count: rowBytes)
        for y in 0..<height {
            let filter = UInt8(y % 5)
            out.append(filter)
            let curStart = y * rowBytes
            let prevStart = (y - 1) * rowBytes
            for i in 0..<rowBytes {
                let x = raw[curStart + i]
                let a = i >= bpp ? raw[curStart + i - bpp] : 0
                let b = y > 0 ? raw[prevStart + i] : zeroRow[i]
                let c = (y > 0 && i >= bpp) ? raw[prevStart + i - bpp] : 0
                let pred: UInt8
                switch filter {
                case 0: pred = 0
                case 1: pred = a
                case 2: pred = b
                case 3: pred = UInt8((Int(a) + Int(b)) >> 1)
                default:
                    let p = Int(a) + Int(b) - Int(c)
                    let pa = abs(p - Int(a)), pb = abs(p - Int(b)), pc = abs(p - Int(c))
                    pred = (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c)
                }
                out.append(x &- pred)
            }
        }
        return out
    }

    @Test("Direct PNG decoder is bit-identical to ImageIO across color types 2, 3, 6 and all 5 PNG filters")
    func directPNGMatchesImageIOBitExact() throws {
        let width = 19, height = 15

        // 1) ColorType 2 (RGB24) with and without sRGB chunk, all 5 filters across rows
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            rgb[i * 3] = UInt8((i * 37) & 0xFF)
            rgb[i * 3 + 1] = UInt8((i * 73 + 11) & 0xFF)
            rgb[i * 3 + 2] = UInt8((i * 19 + 53) & 0xFF)
        }
        let rgbFiltered = Self.filterRows(raw: rgb, width: width, height: height, bpp: 3)
        for includeSRGB in [true, false] {
            let png = try Self.makePNG(
                width: width, height: height, colorType: 2, includeSRGB: includeSRGB, filteredRows: rgbFiltered)
            let direct = try ImageDecoder.decode(png)
            let directBytes = try pixels(direct.image).bytes
            let refBytes = try Self.imageIOCanonicalPixels(png)
            #expect(directBytes == refBytes, "RGB24 mismatch (includeSRGB=\(includeSRGB))")
        }

        // 2) ColorType 3 (Palette < 256 colors) with all 5 filters
        var palette: [UInt8] = []
        for i in 0..<40 {
            palette.append(contentsOf: [UInt8(i * 6), UInt8(255 - i * 5), UInt8((i * 17) & 0xFF)])
        }
        var indices = [UInt8](repeating: 0, count: width * height)
        for i in 0..<indices.count { indices[i] = UInt8((i * 13) % 40) }
        let palFiltered = Self.filterRows(raw: indices, width: width, height: height, bpp: 1)
        let palPNG = try Self.makePNG(
            width: width, height: height, colorType: 3, palette: palette, includeSRGB: true, filteredRows: palFiltered)
        let palDirect = try pixels(try ImageDecoder.decode(palPNG).image).bytes
        let palRef = try Self.imageIOCanonicalPixels(palPNG)
        #expect(palDirect == palRef, "Palette PNG mismatch")

        // 3) ColorType 6 (RGBA32) with opaque, alpha=0 (nonzero hidden RGB), and translucent pixels
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let a: UInt8 =
                switch i % 5 {
                case 0: 255
                case 1: 0
                case 2: 128
                case 3: 64
                default: 200
                }
            rgba[i * 4] = UInt8((i * 29 + 10) & 0xFF)
            rgba[i * 4 + 1] = UInt8((i * 59 + 20) & 0xFF)
            rgba[i * 4 + 2] = UInt8((i * 89 + 30) & 0xFF)
            rgba[i * 4 + 3] = a
        }
        let rgbaFiltered = Self.filterRows(raw: rgba, width: width, height: height, bpp: 4)
        let rgbaPNG = try Self.makePNG(
            width: width, height: height, colorType: 6, includeSRGB: true, filteredRows: rgbaFiltered)
        let rgbaDirect = try pixels(try ImageDecoder.decode(rgbaPNG).image).bytes
        let rgbaRef = try Self.imageIOCanonicalPixels(rgbaPNG)
        #expect(rgbaDirect == rgbaRef, "RGBA32 mismatch")
    }

    @Test("Direct PNG decoder rejects out-of-range palette index")
    func directPNGRejectsOutOfRangePalette() throws {
        let palette: [UInt8] = [10, 20, 30, 40, 50, 60]
        let badPaletteRows: [UInt8] = [0, 0, 1, 0, 2, 0]
        let badPalPNG = try Self.makePNG(
            width: 2, height: 2, colorType: 3, palette: palette, includeSRGB: true, filteredRows: badPaletteRows)
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(badPalPNG) }
    }

    @Test("Direct PNG decoder rejects trailing IDAT bytes")
    func directPNGRejectsTrailingIDAT() throws {
        let goodRows: [UInt8] = [0, 1, 2, 3, 4, 5, 6]
        let stream = try Self.zlibCompress(Data(goodRows))
        var bytes = ContainerCrafting.pngSignature
        bytes += ContainerCrafting.pngChunk(
            "IHDR", ContainerCrafting.bigEndian32(2) + ContainerCrafting.bigEndian32(1) + [8, 2, 0, 0, 0])
        bytes += ContainerCrafting.pngChunk("IDAT", stream)
        bytes += ContainerCrafting.pngChunk("IDAT", [0xDE, 0xAD])
        bytes += ContainerCrafting.pngChunk("IEND", [])
        do {
            _ = try ImageDecoder.decode(Data(bytes))
            Issue.record("expected corrupt")
        } catch {
            #expect(error == .corrupt)
        }
    }

    @Test("Direct PNG decoder rejects invalid filter byte")
    func directPNGRejectsInvalidFilter() throws {
        let badFilterPNG = try Self.makePNG(
            width: 2, height: 1, colorType: 2, includeSRGB: true, filteredRows: [5, 1, 2, 3, 4, 5, 6])
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(badFilterPNG) }
    }

    @Test("Translucent framing backgrounds zero-initialize padding and huge layer translations do not trap")
    func translucentBackgroundZeroedAndHugeTranslationSafe() async throws {
        var raster = try RenderRaster(width: 16, height: 16)
        raster.fill(raster.bounds, with: RGBA(r: 20, g: 40, b: 60, a: 255))
        let img = try #require(raster.makeImage())
        let h = ImagingHarness()
        let asset = try await h.add(img)

        // Translucent solid and gradient backgrounds must blend over zeroed pixels, never stale heap bytes.
        let backgrounds: [Presentation.Background] = [
            .solid(RGBA(r: 200, g: 100, b: 50, a: 128)),
            .linearGradient(
                from: RGBA(r: 255, g: 0, b: 0, a: 128), to: RGBA(r: 0, g: 0, b: 255, a: 255), angleDegrees: 45),
            .radialGradient(center: RGBA(r: 0, g: 255, b: 0, a: 255), edge: RGBA(r: 0, g: 0, b: 0, a: 64)),
        ]
        for bg in backgrounds {
            var doc = Document(asset: asset)
            doc.presentation = Presentation(background: bg, padding: 12, cornerRadius: 4, shadow: nil)
            let first = try pixels(try await h.renderer.render(doc, scale: 1)).bytes
            let second = try pixels(try await h.renderer.render(doc, scale: 1)).bytes
            #expect(first == second, "translucent background render must be deterministic with zero heap noise")
            // Top-left padding pixel at (0,0) must have translucent alpha matching the background (not 255).
            #expect(first[3] < 255, "translucent framing padding must not carry opaque heap garbage")
        }

        // Huge finite integral translation outside Int range must take clipped draw path instead of trapping.
        var hugeDoc = Document(asset: asset)
        hugeDoc.layers[0].placement.translation = Point<DocumentSpace>(x: 1e30, y: 1e30)
        let rendered = try await h.renderer.render(hugeDoc, scale: 1)
        #expect(rendered.width == 16 && rendered.height == 16)

        // Extreme finite linear gradient angle must reduce modulo 360 without overflowing angle * pi.
        var extremeAngleDoc = Document(asset: asset)
        extremeAngleDoc.presentation = Presentation(
            background: .linearGradient(
                from: RGBA(r: 10, g: 20, b: 30, a: 255), to: RGBA(r: 200, g: 210, b: 220, a: 255),
                angleDegrees: 1e308),
            padding: 8, cornerRadius: 0, shadow: nil)
        let gradRendered = try await h.renderer.render(extremeAngleDoc, scale: 1)
        #expect(gradRendered.width == 32 && gradRendered.height == 32)
    }

    @Test("PNG layout rejects malformed or disallowed PLTE chunks across all color types")
    func pngRejectsMalformedPLTEInTruecolorAndGrayscale() throws {
        let rgbRows: [UInt8] = [0, 10, 20, 30, 40, 50, 60]
        let stream = try Self.zlibCompress(Data(rgbRows))
        let ihdrRGB = ContainerCrafting.pngChunk(
            "IHDR", ContainerCrafting.bigEndian32(2) + ContainerCrafting.bigEndian32(1) + [8, 2, 0, 0, 0])
        let badPLTE = ContainerCrafting.pngChunk("PLTE", [1, 2])  // non-multiple of 3
        let goodPLTE = ContainerCrafting.pngChunk("PLTE", [10, 20, 30])
        let idat = ContainerCrafting.pngChunk("IDAT", stream)
        let iend = ContainerCrafting.pngChunk("IEND", [])

        // Malformed PLTE length on truecolor RGB must be rejected.
        let rgbBadPLTE = Data(ContainerCrafting.pngSignature + ihdrRGB + badPLTE + idat + iend)
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(rgbBadPLTE) }

        // PLTE after IDAT on truecolor RGB must be rejected.
        let rgbLatePLTE = Data(ContainerCrafting.pngSignature + ihdrRGB + idat + goodPLTE + iend)
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(rgbLatePLTE) }

        // PLTE on grayscale (colorType 0) is forbidden by PNG spec §11.2.2.
        let grayStream = try Self.zlibCompress(Data([0, 128, 200]))
        let ihdrGray = ContainerCrafting.pngChunk(
            "IHDR", ContainerCrafting.bigEndian32(2) + ContainerCrafting.bigEndian32(1) + [8, 0, 0, 0, 0])
        let grayPLTE = Data(
            ContainerCrafting.pngSignature + ihdrGray + goodPLTE + ContainerCrafting.pngChunk("IDAT", grayStream)
                + iend)
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(grayPLTE) }

        // PNG spec §11.2.3: indexed-color PLTE entries cannot exceed 2^bitDepth (1-, 2-, 4-bit).
        for (depth, tooManyEntries) in [(UInt8(1), 3), (UInt8(2), 5), (UInt8(4), 17)] {
            let ihdrIdx = ContainerCrafting.pngChunk(
                "IHDR", ContainerCrafting.bigEndian32(2) + ContainerCrafting.bigEndian32(1) + [depth, 3, 0, 0, 0])
            let plteOver = ContainerCrafting.pngChunk(
                "PLTE", [UInt8](repeating: 0x40, count: tooManyEntries * 3))
            let idxStream = try Self.zlibCompress(Data([0, 0]))
            let idxPNG = Data(
                ContainerCrafting.pngSignature + ihdrIdx + plteOver + ContainerCrafting.pngChunk("IDAT", idxStream)
                    + iend)
            #expect(throws: ImportError.corrupt) { try ImageDecoder.decode(idxPNG) }
        }
    }

    @Test("ScrollFrame handles non-canonical BGRA and off-origin parent crops in both directions")
    func scrollFrameBGRAAndOffOriginCrops() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let width = 32, height = 32
        // Build a standalone non-canonical BGRA bitmap (premultipliedFirst | byteOrder32Little).
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bgra[i] = UInt8((x * 7) & 0xFF)  // B
                bgra[i + 1] = UInt8((y * 5) & 0xFF)  // G
                bgra[i + 2] = UInt8(((x + y) * 3) & 0xFF)  // R
                bgra[i + 3] = 255  // A
            }
        }
        let bgraProvider = try #require(CGDataProvider(data: Data(bgra) as CFData))
        let bgraImage = try #require(
            unsafe CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: bgraProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let vertical = try #require(ScrollFrame(image: bgraImage, transposed: false))
        let horizontal = try #require(ScrollFrame(image: bgraImage, transposed: true))
        #expect(vertical.width == width && vertical.height == height)
        #expect(horizontal.width == height && horizontal.height == width)
        // Verify pixel (10, 8) converted from BGRA to canonical RGBA accurately in both orientations.
        let pIdx = (8 * width + 10) * 4
        #expect(vertical.pixels[pIdx] == UInt8(((10 + 8) * 3) & 0xFF))
        #expect(vertical.pixels[pIdx + 1] == UInt8((8 * 5) & 0xFF))
        #expect(vertical.pixels[pIdx + 2] == UInt8((10 * 7) & 0xFF))
        #expect(vertical.pixels[pIdx + 3] == 255)
        let tIdx = (10 * height + 8) * 4
        #expect(horizontal.pixels[tIdx] == UInt8(((10 + 8) * 3) & 0xFF))
        #expect(horizontal.pixels[tIdx + 1] == UInt8((8 * 5) & 0xFF))
        #expect(horizontal.pixels[tIdx + 2] == UInt8((10 * 7) & 0xFF))
        #expect(horizontal.pixels[tIdx + 3] == 255)

        // Build a 64x64 canonical RGBA parent with red top-left quadrant and green bottom-right quadrant,
        // then crop the bottom-right 32x32 off-origin subimage. ScrollFrame must sample green, not red.
        var parent = [UInt8](repeating: 0, count: 64 * 64 * 4)
        for y in 0..<64 {
            for x in 0..<64 {
                let i = (y * 64 + x) * 4
                let inBR = x >= 32 && y >= 32
                parent[i] = inBR ? 10 : 240
                parent[i + 1] = inBR ? 220 : 20
                parent[i + 2] = 30
                parent[i + 3] = 255
            }
        }
        let parentProvider = try #require(CGDataProvider(data: Data(parent) as CFData))
        let parentImage = try #require(
            unsafe CGImage(
                width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 64 * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: RenderRaster.bitmapInfo),
                provider: parentProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let cropped = try #require(parentImage.cropping(to: CGRect(x: 32, y: 32, width: 32, height: 32)))
        let cropFrame = try #require(ScrollFrame(image: cropped, transposed: false))
        #expect(cropFrame.pixels[0] == 10 && cropFrame.pixels[1] == 220 && cropFrame.pixels[2] == 30)
    }

    private static func makeExifTIFF(littleEndian: Bool, orientation: UInt16?) -> [UInt8] {
        func w16(_ v: UInt16) -> [UInt8] {
            littleEndian ? [UInt8(v & 0xFF), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xFF)]
        }
        func w32(_ v: UInt32) -> [UInt8] {
            littleEndian
                ? [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
                : [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        var out: [UInt8] = littleEndian ? [0x49, 0x49] : [0x4D, 0x4D]
        out += w16(42) + w32(8)
        if let orientation {
            out += w16(1)
            out += w16(0x0112) + w16(3) + w32(1) + w16(orientation) + w16(0)
        } else {
            out += w16(0)
        }
        out += w32(0)
        return out
    }

    @Test("PNG eXIf identity orientation stays on direct path while rotated/duplicate/malformed fail closed to ImageIO")
    func pngExifOrientationRouting() throws {
        let width = 12, height = 8
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                rgb[i] = UInt8((x * 19 + 5) & 0xFF)
                rgb[i + 1] = UInt8((y * 29 + 11) & 0xFF)
                rgb[i + 2] = UInt8(((x + y) * 13) & 0xFF)
            }
        }
        let filtered = Self.filterRows(raw: rgb, width: width, height: height, bpp: 3)
        let stream = try Self.zlibCompress(Data(filtered))
        let ihdr = ContainerCrafting.pngChunk(
            "IHDR",
            ContainerCrafting.bigEndian32(UInt32(width)) + ContainerCrafting.bigEndian32(UInt32(height))
                + [8, 2, 0, 0, 0])
        let srgb = ContainerCrafting.pngChunk("sRGB", [0])
        let idat = ContainerCrafting.pngChunk("IDAT", stream)
        let iend = ContainerCrafting.pngChunk("IEND", [])

        // Identity orientation (LE & BE) and absent orientation tag stay eligible for direct decode.
        for (le, orient) in [(true, UInt16?(1)), (false, UInt16?(1)), (true, nil)] {
            let exif = ContainerCrafting.pngChunk("eXIf", Self.makeExifTIFF(littleEndian: le, orientation: orient))
            let png = Data(ContainerCrafting.pngSignature + ihdr + srgb + exif + idat + iend)
            let layout = try DecodePNGStructure.layout(png)
            #expect(!layout.hasColorOrTransparencyOverride)
            let direct = try ImageDecoder.decode(png)
            #expect(try pixels(direct.image).bytes == Self.imageIOCanonicalPixels(png))
            let thumb = try ImageDecoder.decodeThumbnail(png, maxPixelSize: 6)
            #expect(thumb.image.width == 6 && thumb.image.height == 4)
        }

        // Rotated orientation (6 = 90° CW) must set override flag and swap output dimensions via ImageIO.
        let exifRot = ContainerCrafting.pngChunk("eXIf", Self.makeExifTIFF(littleEndian: false, orientation: 6))
        let rotPNG = Data(ContainerCrafting.pngSignature + ihdr + srgb + exifRot + idat + iend)
        let rotLayout = try DecodePNGStructure.layout(rotPNG)
        #expect(rotLayout.hasColorOrTransparencyOverride)
        let rotDecoded = try ImageDecoder.decode(rotPNG)
        #expect(rotDecoded.image.width == height && rotDecoded.image.height == width)

        // Duplicate eXIf or truncated TIFF payload must fail closed to override=true.
        let exif1 = ContainerCrafting.pngChunk("eXIf", Self.makeExifTIFF(littleEndian: true, orientation: 1))
        let dupPNG = Data(ContainerCrafting.pngSignature + ihdr + srgb + exif1 + exifRot + idat + iend)
        #expect(try DecodePNGStructure.layout(dupPNG).hasColorOrTransparencyOverride)

        let badExif = ContainerCrafting.pngChunk("eXIf", [0x45, 0x78, 0x69, 0x66, 0x00, 0x00])
        let badPNG = Data(ContainerCrafting.pngSignature + ihdr + srgb + badExif + idat + iend)
        #expect(try DecodePNGStructure.layout(badPNG).hasColorOrTransparencyOverride)

        // TIFF 6.0 §2: truncating the trailing 4-byte next-IFD offset must fail closed to ImageIO.
        let fullIdentityTIFF = Self.makeExifTIFF(littleEndian: true, orientation: 1)
        let truncatedTIFF = Array(fullIdentityTIFF.dropLast(4))
        let truncExif = ContainerCrafting.pngChunk("eXIf", truncatedTIFF)
        let truncPNG = Data(ContainerCrafting.pngSignature + ihdr + srgb + truncExif + idat + iend)
        #expect(try DecodePNGStructure.layout(truncPNG).hasColorOrTransparencyOverride)
    }

    @Test("Parallel DirectPNGEncoder (RGB24 and translucent RGBA32) round-trips bit-exact with RED-02 zeroing")
    func parallelDirectPNGEncoderRoundTripAndRED02() throws {
        // Large enough (>= 262,144 pixels & >= 512 rows) to exercise multi-band parallel deflate + adler32/crc32 combine.
        let width = 640, height = 520

        // 1) Opaque photo-like and interface-like images (colorType 2).
        var opaqueRaster = try RenderRaster(width: width, height: height)
        opaqueRaster.withMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    ptr[i] = UInt8((x &* 17 ^ y &* 31) & 0xFF)
                    ptr[i + 1] = UInt8((x &* 13 &+ y &* 7) & 0xFF)
                    ptr[i + 2] = UInt8((x ^ (y &* 23)) & 0xFF)
                    ptr[i + 3] = 255
                }
            }
        }
        let opaqueImg = try #require(opaqueRaster.makeImage())
        let opaquePNG = try #require(
            DirectPNGEncoder.encodeOpaqueRGBX(opaqueRaster.bytes, width: width, height: height, bytesPerRow: width * 4))
        #expect(try ExportContainerFilter.png(opaquePNG) == opaquePNG)
        let decodedOpaque = try ImageDecoder.decode(opaquePNG)
        #expect(try pixels(decodedOpaque.image).bytes == pixels(opaqueImg).bytes)
        // Cross-check with ImageIO directly to guarantee RFC 1950 zlib / Adler-32 / CRC-32 compliance.
        #expect(try Self.imageIOCanonicalPixels(opaquePNG) == pixels(opaqueImg).bytes)

        // 2) Translucent RGBA32 with alpha==0 carrying dirty RGB bytes (must be zeroed per RED-02).
        var transRaster = try RenderRaster(width: width, height: height)
        transRaster.withMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    if (x + y) % 7 == 0 {
                        // Intentionally plant nonzero RGB under alpha == 0 to verify RED-02 scrubbing.
                        ptr[i] = 200; ptr[i + 1] = 150; ptr[i + 2] = 100; ptr[i + 3] = 0
                    } else if (x + y) % 3 == 0 {
                        // Premultiplied 50% translucent pixel.
                        ptr[i] = 60; ptr[i + 1] = 40; ptr[i + 2] = 20; ptr[i + 3] = 128
                    } else {
                        ptr[i] = UInt8(x & 0xFF); ptr[i + 1] = UInt8(y & 0xFF); ptr[i + 2] = 90; ptr[i + 3] = 255
                    }
                }
            }
        }
        let transImg = try #require(transRaster.makeImage())
        let transPNG = try #require(DirectPNGEncoder.encodeTranslucentCanonical(transImg))
        #expect(try ExportContainerFilter.png(transPNG) == transPNG)
        let decodedTrans = try pixels(try ImageDecoder.decode(transPNG).image).bytes
        let imageIOTrans = try Self.imageIOCanonicalPixels(transPNG)
        #expect(decodedTrans == imageIOTrans)

        // Inspect raw straight-alpha PNG bytes BEFORE canonicalization (RED-02: canonicalization
        // clears RGB under alpha==0, so only raw straight-alpha proves the encoder scrubbed them).
        let straight = try #require(ContainerInspector.straightRGBAIfAvailable(transPNG))
        var transparentCount = 0
        var expectedTransparent = 0
        for y in 0..<height {
            for x in 0..<width where (x + y) % 7 == 0 { expectedTransparent += 1 }
        }
        for idx in stride(from: 0, to: straight.bytes.count, by: 4) where straight.bytes[idx + 3] == 0 {
            transparentCount += 1
            #expect(
                straight.bytes[idx] == 0 && straight.bytes[idx + 1] == 0 && straight.bytes[idx + 2] == 0,
                "straight-alpha PNG leaked nonzero RGB under alpha==0 at byte \(idx)")
        }
        #expect(transparentCount == expectedTransparent && transparentCount > 0)

        // 3) Periodic non-adjacent translucent pattern classified as `.photographic` must retry with
        // LZ77 (`.mixed`) when Huffman-only exceeds `maxHuffmanBytes`, shrinking drastically.
        var periodicRaster = try RenderRaster(width: 512, height: 512)
        periodicRaster.withMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<512 {
                for x in 0..<512 {
                    let i = (y * 512 + x) * 4
                    let v = UInt8((y % 2 == 0 ? x : 2 * x) & 0xFF)
                    let a: UInt8 = x == 0 ? 0 : 255
                    ptr[i] = a == 0 ? 0 : v
                    ptr[i + 1] = a == 0 ? 0 : v
                    ptr[i + 2] = a == 0 ? 0 : v
                    ptr[i + 3] = a
                }
            }
        }
        let periodicImg = try #require(periodicRaster.makeImage())
        let huffOnly = try #require(DirectPNGEncoder.encodeTranslucentCanonical(periodicImg, maxHuffmanBytes: Int.max))
        let retriedLZ77 = try #require(
            DirectPNGEncoder.encodeTranslucentCanonical(periodicImg, maxHuffmanBytes: 65_536))
        #expect(retriedLZ77.count * 4 < huffOnly.count, "LZ77 retry should shrink periodic pattern substantially")
        #expect(try pixels(try ImageDecoder.decode(retriedLZ77).image).bytes == pixels(periodicImg).bytes)
    }

    @Test(
        "9-slice shadow and outer-border gradient clipping match full CoreGraphics rendering and handle extreme values")
    func nineSliceShadowAndOuterBorderParity() async throws {
        let harness = ImagingHarness()
        let img = try ChartFixture.geometryChart(width: 240, height: 180)
        let asset = try await harness.add(img)

        let cases: [Presentation] = [
            Presentation(
                background: .linearGradient(
                    from: RGBA(r: 99, g: 99, b: 102), to: RGBA(r: 44, g: 44, b: 46), angleDegrees: 135),
                padding: 32, cornerRadius: 16, shadow: .init(radius: 12, offsetY: 6.4, opacity: 0.45)),
            Presentation(
                background: .radialGradient(center: RGBA(r: 40, g: 80, b: 200), edge: RGBA(r: 10, g: 20, b: 40)),
                padding: 28, cornerRadius: 12, shadow: .init(radius: 10, offsetY: -4.3, opacity: 0.5)),
            Presentation(
                background: .blurredCapture,
                padding: 24, cornerRadius: 0, shadow: .init(radius: 8, offsetY: 4, opacity: 0.4)),
        ]
        for pres in cases {
            var doc = Document(asset: asset)
            doc.presentation = pres
            let fast = try pixels(try await harness.renderer.render(doc, scale: 1))
            let repeatRender = try pixels(try await harness.renderer.render(doc, scale: 1))
            #expect(fast.bytes == repeatRender.bytes)
            // Verify the card interior copied intact at (padding + 40, padding + 40).
            let pad = Int(pres.padding)
            let srcPix = try pixels(img)
            #expect(fast.pixel(x: pad + 40, y: pad + 40) == srcPix.pixel(x: 40, y: 40))
        }

        // Direct pixel-parity check: compare fast path (9-slice shadow + outerBorderRects + memcpy interior)
        // against the exact original CoreGraphics algorithm (full drawBackground, full setShadow,
        // restore background clipped to card with .copy, then drawUpright clipped to card).
        for shadowOpt in [nil, Presentation.Shadow(radius: 12, offsetY: 6.4, opacity: 0.45)] as [Presentation.Shadow?] {
            let pad = 32
            let radius = 16.0
            let fromColor = RGBA(r: 99, g: 99, b: 102)
            let toColor = RGBA(r: 44, g: 44, b: 46)
            var doc = Document(asset: asset)
            doc.presentation = Presentation(
                background: .linearGradient(from: fromColor, to: toColor, angleDegrees: 135),
                padding: Double(pad), cornerRadius: radius, shadow: shadowOpt)
            let fastOut = try pixels(try await harness.renderer.render(doc, scale: 1))

            let outW = fastOut.width, outH = fastOut.height
            var refRaster = try RenderRaster(width: outW, height: outH)
            let full = CGRect(x: 0, y: 0, width: outW, height: outH)
            let cardRect = CGRect(x: pad, y: pad, width: img.width, height: img.height)
            let cardPath = CGMutablePath()
            cardPath.addRoundedRect(in: cardRect, cornerWidth: radius, cornerHeight: radius)
            let drawGrad: (CGContext) -> Void = { ctx in
                let space = RenderRaster.colorSpace!
                let grad = unsafe CGGradient(
                    colorsSpace: space, colors: [fromColor.cgColor, toColor.cgColor] as CFArray, locations: [0, 1])!
                let rad = 135.0 * .pi / 180.0
                let dx = cos(rad), dy = sin(rad)
                let half = (abs(full.width * dx) + abs(full.height * dy)) / 2
                ctx.drawLinearGradient(
                    grad, start: CGPoint(x: full.midX - dx * half, y: full.midY - dy * half),
                    end: CGPoint(x: full.midX + dx * half, y: full.midY + dy * half),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            try refRaster.withTopLeftContext { ctx in
                drawGrad(ctx)
                if let shadow = shadowOpt {
                    let far = full.width + full.height + 64
                    ctx.saveGState()
                    ctx.setShadow(
                        offset: CGSize(width: -far, height: -shadow.offsetY), blur: shadow.radius,
                        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: shadow.opacity))
                    ctx.translateBy(x: far, y: 0)
                    ctx.addPath(cardPath)
                    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                    ctx.fillPath()
                    ctx.restoreGState()
                    ctx.saveGState()
                    ctx.addPath(cardPath)
                    ctx.clip()
                    ctx.setBlendMode(.copy)
                    drawGrad(ctx)
                    ctx.restoreGState()
                }
                ctx.saveGState()
                ctx.addPath(cardPath)
                ctx.clip()
                ctx.interpolationQuality = .none
                DrawingPrimitives.drawUpright(img, in: cardRect, ctx)
                ctx.restoreGState()
            }
            let refOut = try pixels(try #require(refRaster.makeImage()))
            var maxDiff = 0
            var worst = (0, 0, color(0, 0, 0, 0), color(0, 0, 0, 0))
            for y in 0..<outH {
                for x in 0..<outW {
                    let fp = fastOut.pixel(x: x, y: y)
                    let rp = refOut.pixel(x: x, y: y)
                    let d = max(
                        abs(Int(fp.r) - Int(rp.r)), abs(Int(fp.g) - Int(rp.g)),
                        abs(Int(fp.b) - Int(rp.b)), abs(Int(fp.a) - Int(rp.a)))
                    if d > maxDiff {
                        maxDiff = d
                        worst = (x, y, fp, rp)
                    }
                }
            }
            #expect(
                maxDiff <= 1,
                "shadow=\(shadowOpt != nil) drifted by \(maxDiff)/255 at (\(worst.0),\(worst.1)) fast=\(worst.2) ref=\(worst.3)"
            )
        }

        // Extreme finite shadow parameters must not trap in Int(...) conversion (fail back cleanly to CG).
        var extreme = Document(asset: asset)
        extreme.presentation = Presentation(
            background: .solid(RGBA(r: 20, g: 30, b: 40)), padding: 16, cornerRadius: 8,
            shadow: .init(radius: 1e30, offsetY: 1e30, opacity: 0.5))
        let extremeRendered = try await harness.renderer.render(extreme, scale: 1)
        #expect(extremeRendered.width == 272 && extremeRendered.height == 212)
    }

    @Test("AutoCrop zero-copy canonical path matches non-canonical images")
    func autoCropZeroCopyParity() throws {
        var raster = try RenderRaster(width: 80, height: 60)
        raster.fill(raster.bounds, with: RGBA(r: 240, g: 240, b: 240, a: 255))
        raster.fill(PixelRect(x: 15, y: 12, width: 30, height: 20), with: RGBA(r: 20, g: 90, b: 180, a: 255))
        let canonical = try #require(raster.makeImage())
        let expected = PixelRect(x: 15, y: 12, width: 30, height: 20)
        #expect(AutoCrop.trimmedRect(of: canonical) == expected)

        // Build non-canonical BGRA image with identical visual content.
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bgra = [UInt8](repeating: 0, count: 80 * 60 * 4)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            bgra[i] = raster.bytes[i + 2]
            bgra[i + 1] = raster.bytes[i + 1]
            bgra[i + 2] = raster.bytes[i]
            bgra[i + 3] = raster.bytes[i + 3]
        }
        let provider = try #require(CGDataProvider(data: Data(bgra) as CFData))
        let nonCanonical = try #require(
            unsafe CGImage(
                width: 80, height: 60, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 80 * 4, space: space,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        #expect(AutoCrop.trimmedRect(of: nonCanonical) == expected)
    }

    @Test("In-place pixelate and erase modify only target pixels and handle all edge configurations")
    func inPlacePixelateAndEraseBounds() throws {
        var base = try RenderRaster(width: 40, height: 30)
        base.withMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<30 {
                for x in 0..<40 {
                    let i = (y * 40 + x) * 4
                    ptr[i] = UInt8((x * 6) & 0xFF)
                    ptr[i + 1] = UInt8((y * 8) & 0xFF)
                    ptr[i + 2] = 120
                    ptr[i + 3] = 255
                }
            }
        }
        let original = base.bytes

        var pix = base
        let pixTarget = PixelRect(x: 8, y: 6, width: 16, height: 12)
        RenderEffects.pixelate(&pix, rect: pixTarget, blockSize: 4)
        for y in 0..<30 {
            for x in 0..<40 where !pixTarget.contains(x: x, y: y) {
                let i = (y * 40 + x) * 4
                #expect(pix.bytes[i..<(i + 4)] == original[i..<(i + 4)])
            }
        }

        // Test 4-edge interior, corner (2-edge), 1-edge, 3-edge, and full-canvas (0-edge) erase,
        // verifying BOTH outer pixel preservation AND interior parity against a scalar reference.
        func scalarReferenceErase(_ src: RenderRaster, rect: PixelRect) -> Data {
            var out = src.bytes
            let rw = src.width, rh = src.height
            let hasLeft = rect.x > 0, hasRight = rect.maxX < rw
            let hasTop = rect.y > 0, hasBottom = rect.maxY < rh
            guard hasLeft || hasRight || hasTop || hasBottom else { return out }
            for y in 0..<rect.height {
                for x in 0..<rect.width {
                    var acc = [0.0, 0.0, 0.0, 0.0]
                    var wSum = 0.0
                    func add(_ sx: Int, _ sy: Int, _ w: Double) {
                        let si = (sy * rw + sx) * 4
                        for c in 0..<4 { acc[c] += Double(src.bytes[si + c]) * w }
                        wSum += w
                    }
                    if hasLeft { add(rect.x - 1, rect.y + y, 1.0 / Double(x + 1)) }
                    if hasRight { add(rect.maxX, rect.y + y, 1.0 / Double(rect.width - x)) }
                    if hasTop { add(rect.x + x, rect.y - 1, 1.0 / Double(y + 1)) }
                    if hasBottom { add(rect.x + x, rect.maxY, 1.0 / Double(rect.height - y)) }
                    let di = ((rect.y + y) * rw + (rect.x + x)) * 4
                    for c in 0..<4 { out[di + c] = UInt8(min(max((acc[c] / wSum).rounded(), 0), 255)) }
                }
            }
            return out
        }

        for rect in [
            PixelRect(x: 6, y: 5, width: 12, height: 10),  // 4-edge interior
            PixelRect(x: 0, y: 0, width: 10, height: 10),  // 2-edge top-left corner
            PixelRect(x: 30, y: 20, width: 10, height: 10),  // 2-edge bottom-right corner
            PixelRect(x: 0, y: 0, width: 40, height: 10),  // 1-edge bottom only
            PixelRect(x: 0, y: 5, width: 15, height: 12),  // 3-edge missing left
            PixelRect(x: 0, y: 0, width: 40, height: 30),  // 0-edge full canvas
        ] {
            var erased = base
            RenderEffects.erase(&erased, rect: rect)
            for y in 0..<30 {
                for x in 0..<40 where !rect.contains(x: x, y: y) {
                    let i = (y * 40 + x) * 4
                    #expect(erased.bytes[i..<(i + 4)] == original[i..<(i + 4)])
                }
            }
            if rect.width < 40 || rect.height < 30 {
                let ref = scalarReferenceErase(base, rect: rect)
                for y in rect.y..<rect.maxY {
                    for x in rect.x..<rect.maxX {
                        let i = (y * 40 + x) * 4
                        for c in 0..<4 {
                            #expect(abs(Int(erased.bytes[i + c]) - Int(ref[i + c])) <= 1)
                        }
                    }
                }
            }
        }

        // Large 3000x3000 white pixelate block must not overflow the channel sum accumulator.
        var big = try RenderRaster(width: 3_000, height: 3_000)
        big.fill(big.bounds, with: .white)
        RenderEffects.pixelate(&big, rect: big.bounds, blockSize: 3_000)
        #expect(big.bytes[0] == 255 && big.bytes[1] == 255 && big.bytes[2] == 255 && big.bytes[3] == 255)
    }
}

private extension PixelRect {
    func contains(x: Int, y: Int) -> Bool {
        x >= self.x && x < maxX && y >= self.y && y < maxY
    }
}
