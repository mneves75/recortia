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
}
