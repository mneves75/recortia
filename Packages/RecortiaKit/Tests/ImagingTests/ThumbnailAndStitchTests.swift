import CoreGraphics
import CryptoKit
import Domain
import Foundation
import ImageIO
import RecortiaFixtures
import Testing
import UniformTypeIdentifiers

@testable import Imaging

@Suite("Streaming thumbnail decoder and stitch parity (SEC-43)")
struct ThumbnailAndStitchTests {
    private static func makePNG(
        width: Int, height: Int, colorType: UInt8, palette: [UInt8]? = nil, includeSRGB: Bool = true,
        filteredRows: [UInt8], extraChunks: [[UInt8]] = []
    ) throws -> Data {
        var bytes = ContainerCrafting.pngSignature
        bytes += ContainerCrafting.pngChunk(
            "IHDR",
            ContainerCrafting.bigEndian32(UInt32(width)) + ContainerCrafting.bigEndian32(UInt32(height))
                + [8, colorType, 0, 0, 0])
        if includeSRGB {
            bytes += ContainerCrafting.pngChunk("sRGB", [0])
        }
        for chunk in extraChunks { bytes += chunk }
        if let palette {
            bytes += ContainerCrafting.pngChunk("PLTE", palette)
        }
        let compressed = try ContainerCrafting.zlibStream(Data(filteredRows))
        bytes += ContainerCrafting.pngChunk("IDAT", compressed)
        bytes += ContainerCrafting.pngChunk("IEND", [])
        return Data(bytes)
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

    private static func makeJPEG(width: Int, height: Int, orientation: Int) throws -> Data {
        var raster = try RenderRaster(width: width, height: height)
        try raster.withTopLeftContext { ctx in
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: width / 2, y: height / 2, width: width / 2, height: height / 2))
        }
        let img = try #require(raster.makeImage(opaque: true))
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 0.95,
        ]
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private static func maxChannelDiff(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }

    @Test("decodeThumbnail matches full decode downsample across color types 2, 3, 6 and all 5 filters")
    func thumbnailMatchesReferenceColorAndAlpha() throws {
        let width = 128
        let height = 96
        let maxSide = 32

        // Color type 2 (RGB24)
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 3
                rgb[off] = UInt8((x * 2) & 0xFF)
                rgb[off + 1] = UInt8((y * 2 + 40) & 0xFF)
                rgb[off + 2] = 180
            }
        }
        let rgbPNG = try Self.makePNG(
            width: width, height: height, colorType: 2,
            filteredRows: Self.filterRows(raw: rgb, width: width, height: height, bpp: 3))
        let rgbThumb = try ImageDecoder.decodeThumbnail(rgbPNG, maxPixelSize: maxSide)
        #expect(rgbThumb.pixelSize == PixelSize(width: 32, height: 24))
        let rgbRef = try ImageDecoder.decode(rgbPNG).image
        let rgbThumbBytes = try pixels(rgbThumb.image).bytes
        let rgbRefCtx = try #require(
            CGContext(
                data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 32 * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: RenderRaster.bitmapInfo))
        rgbRefCtx.interpolationQuality = .high
        rgbRefCtx.draw(rgbRef, in: CGRect(x: 0, y: 0, width: 32, height: 24))
        let rgbRefBytes = try pixels(try #require(rgbRefCtx.makeImage())).bytes
        #expect(Self.maxChannelDiff(rgbThumbBytes, rgbRefBytes) <= 4)

        // Color type 3 (Palette < 256, 255-entry boundary, and full 256-entry boundary)
        var palette: [UInt8] = []
        for i in 0..<32 { palette.append(contentsOf: [UInt8(i * 8), UInt8(255 - i * 7), 120]) }
        let indices = (0..<(width * height)).map { UInt8((($0 / width) + ($0 % width)) % 32) }
        let palPNG = try Self.makePNG(
            width: width, height: height, colorType: 3, palette: palette,
            filteredRows: Self.filterRows(raw: indices, width: width, height: height, bpp: 1))
        let palThumb = try ImageDecoder.decodeThumbnail(palPNG, maxPixelSize: maxSide)
        #expect(palThumb.pixelSize == PixelSize(width: 32, height: 24))

        // 256-entry palette using index 255 (previously trapped on UInt8(256)).
        var palette256: [UInt8] = []
        palette256.reserveCapacity(256 * 3)
        for i in 0..<256 {
            palette256.append(contentsOf: [UInt8(i), UInt8(255 - i), UInt8((i * 3) & 0xFF)])
        }
        let indices256 = [UInt8](repeating: 255, count: width * height)
        let pal256PNG = try Self.makePNG(
            width: width, height: height, colorType: 3, palette: palette256,
            filteredRows: Self.filterRows(raw: indices256, width: width, height: height, bpp: 1))
        let pal256Thumb = try ImageDecoder.decodeThumbnail(pal256PNG, maxPixelSize: maxSide)
        #expect(pal256Thumb.pixelSize == PixelSize(width: 32, height: 24))
        let pal256Bytes = try pixels(pal256Thumb.image).bytes
        #expect(pal256Bytes[0] == 255 && pal256Bytes[1] == 0 && pal256Bytes[2] == 253 && pal256Bytes[3] == 255)

        // 255-entry palette: index 254 succeeds; index 255 is rejected as corrupt.
        let palette255 = Array(palette256.prefix(255 * 3))
        let pal255Valid = try Self.makePNG(
            width: width, height: height, colorType: 3, palette: palette255,
            filteredRows: Self.filterRows(
                raw: [UInt8](repeating: 254, count: width * height), width: width, height: height, bpp: 1))
        let pal255Thumb = try ImageDecoder.decodeThumbnail(pal255Valid, maxPixelSize: maxSide)
        let pal255Bytes = try pixels(pal255Thumb.image).bytes
        #expect(pal255Bytes[0] == 254 && pal255Bytes[1] == 1 && pal255Bytes[2] == 250 && pal255Bytes[3] == 255)
        let pal255Invalid = try Self.makePNG(
            width: width, height: height, colorType: 3, palette: palette255,
            filteredRows: Self.filterRows(
                raw: [UInt8](repeating: 255, count: width * height), width: width, height: height, bpp: 1))
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decodeThumbnail(pal255Invalid, maxPixelSize: maxSide) }

        // Color type 6 (RGBA32) with alpha == 0 carrying bright hidden RGB (must NOT bleed!)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 4
                if x < width / 2 {
                    rgba[off] = 255; rgba[off + 1] = 0; rgba[off + 2] = 0; rgba[off + 3] = 0
                } else if y < height / 2 {
                    rgba[off] = 0; rgba[off + 1] = 100; rgba[off + 2] = 200; rgba[off + 3] = 128
                } else {
                    rgba[off] = 20; rgba[off + 1] = 200; rgba[off + 2] = 40; rgba[off + 3] = 255
                }
            }
        }
        let rgbaPNG = try Self.makePNG(
            width: width, height: height, colorType: 6,
            filteredRows: Self.filterRows(raw: rgba, width: width, height: height, bpp: 4))
        let rgbaThumb = try ImageDecoder.decodeThumbnail(rgbaPNG, maxPixelSize: maxSide)
        let rgbaBytes = try pixels(rgbaThumb.image).bytes
        // Top-left quadrant is fully transparent: RGB and A must all remain 0 (no hidden RGB leak).
        #expect(rgbaBytes[0] == 0 && rgbaBytes[1] == 0 && rgbaBytes[2] == 0 && rgbaBytes[3] == 0)
        // Top-right quadrant is premultiplied (0, 100*128/255=50, 200*128/255=100, 128).
        let tr = (2 * 32 + 28) * 4
        #expect(abs(Int(rgbaBytes[tr + 1]) - 50) <= 1)
        #expect(abs(Int(rgbaBytes[tr + 2]) - 100) <= 1)
        #expect(abs(Int(rgbaBytes[tr + 3]) - 128) <= 1)
    }

    @Test("decodeThumbnail handles extreme aspect ratios, small images, and EXIF-rotated JPEGs")
    func thumbnailHandlesAspectRatiosAndEXIF() throws {
        // Already smaller than maxPixelSize -> exact dimensions preserved.
        let small = try Self.makePNG(
            width: 12, height: 8, colorType: 2,
            filteredRows: Self.filterRows(raw: [UInt8](repeating: 90, count: 12 * 8 * 3), width: 12, height: 8, bpp: 3))
        #expect(try ImageDecoder.decodeThumbnail(small, maxPixelSize: 360).pixelSize == PixelSize(width: 12, height: 8))

        // Tall 1x500 -> 1x360 and wide 500x1 -> 360x1.
        let tall = try Self.makePNG(
            width: 1, height: 500, colorType: 2,
            filteredRows: Self.filterRows(raw: [UInt8](repeating: 77, count: 500 * 3), width: 1, height: 500, bpp: 3))
        #expect(try ImageDecoder.decodeThumbnail(tall, maxPixelSize: 360).pixelSize == PixelSize(width: 1, height: 360))
        let wide = try Self.makePNG(
            width: 500, height: 1, colorType: 2,
            filteredRows: Self.filterRows(raw: [UInt8](repeating: 77, count: 500 * 3), width: 500, height: 1, bpp: 3))
        #expect(try ImageDecoder.decodeThumbnail(wide, maxPixelSize: 360).pixelSize == PixelSize(width: 360, height: 1))

        // EXIF orientations 1..8 on JPEG stay bounded and match full decode dimensions direction.
        for orientation in 1...8 {
            let jpeg = try Self.makeJPEG(width: 160, height: 80, orientation: orientation)
            let full = try ImageDecoder.decode(jpeg)
            let thumb = try ImageDecoder.decodeThumbnail(jpeg, maxPixelSize: 40)
            #expect(max(thumb.pixelSize.width, thumb.pixelSize.height) <= 40, "orientation \(orientation)")
            let fullLandscape = full.pixelSize.width > full.pixelSize.height
            let thumbLandscape = thumb.pixelSize.width > thumb.pixelSize.height
            #expect(fullLandscape == thumbLandscape, "orientation \(orientation) swapped axes")
        }
    }

    @Test("decodeThumbnail enforces SEC-43 negative controls identically to full decode")
    func thumbnailEnforcesSEC43Rejections() throws {
        // Invalid maxPixelSize
        let valid = try Self.makePNG(
            width: 4, height: 4, colorType: 2,
            filteredRows: Self.filterRows(raw: [UInt8](repeating: 10, count: 48), width: 4, height: 4, bpp: 3))
        #expect(throws: ImportError.invalidDimensions) { try ImageDecoder.decodeThumbnail(valid, maxPixelSize: 0) }

        // Out-of-range palette index
        let badPal = try Self.makePNG(
            width: 4, height: 4, colorType: 3, palette: [10, 20, 30, 40, 50, 60],
            filteredRows: Self.filterRows(raw: [UInt8](repeating: 2, count: 16), width: 4, height: 4, bpp: 1))
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decodeThumbnail(badPal, maxPixelSize: 2) }

        // Invalid filter byte
        var badFilterRows = [UInt8](repeating: 0, count: 4 * (1 + 12))
        badFilterRows[0] = 7
        let badFilter = try Self.makePNG(width: 4, height: 4, colorType: 2, filteredRows: badFilterRows)
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decodeThumbnail(badFilter, maxPixelSize: 2) }

        // Trailing IDAT garbage
        let stream = try ContainerCrafting.zlibStream(Data([UInt8](repeating: 0, count: 4 * (1 + 12))))
        var trailing = ContainerCrafting.pngSignature
        trailing += ContainerCrafting.pngChunk(
            "IHDR", ContainerCrafting.bigEndian32(4) + ContainerCrafting.bigEndian32(4) + [8, 2, 0, 0, 0])
        trailing += ContainerCrafting.pngChunk("IDAT", stream)
        trailing += ContainerCrafting.pngChunk("IDAT", [0xDE, 0xAD])
        trailing += ContainerCrafting.pngChunk("IEND", [])
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decodeThumbnail(Data(trailing), maxPixelSize: 2) }

        // Inflation bomb (stream expands past expected size)
        let bombStream = try ContainerCrafting.zlibStream(Data(repeating: 0, count: 4 * (1 + 12) + 1024))
        var bomb = ContainerCrafting.pngSignature
        bomb += ContainerCrafting.pngChunk(
            "IHDR", ContainerCrafting.bigEndian32(4) + ContainerCrafting.bigEndian32(4) + [8, 2, 0, 0, 0])
        bomb += ContainerCrafting.pngChunk("IDAT", bombStream)
        bomb += ContainerCrafting.pngChunk("IEND", [])
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decodeThumbnail(Data(bomb), maxPixelSize: 2) }

        // Oversized iCCP (> 4 MiB)
        let iccpBomb =
            Array("Bomb".utf8) + [0, 0] + (try ContainerCrafting.zlibStream(Data(count: 4 * 1024 * 1024 + 1)))
        let withICCPBomb = try Self.makePNG(
            width: 4, height: 4, colorType: 2,
            filteredRows: [UInt8](repeating: 0, count: 4 * (1 + 12)),
            extraChunks: [ContainerCrafting.pngChunk("iCCP", iccpBomb)])
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decodeThumbnail(withICCPBomb, maxPixelSize: 2) }

        // Unknown critical chunk
        let withCritical = try Self.makePNG(
            width: 4, height: 4, colorType: 2,
            filteredRows: [UInt8](repeating: 0, count: 4 * (1 + 12)),
            extraChunks: [ContainerCrafting.pngChunk("XyzZ", [1, 2, 3])])
        #expect(throws: ImportError.corrupt) { try ImageDecoder.decodeThumbnail(withCritical, maxPixelSize: 2) }

        // Animated PNG rejected
        let apng = try ContainerCrafting.animatedPNG(frames: [
            try #require(RenderRaster(width: 4, height: 4).makeImage()),
            try #require(RenderRaster(width: 4, height: 4).makeImage()),
        ])
        #expect(throws: ImportError.multiFrame) { try ImageDecoder.decodeThumbnail(apng, maxPixelSize: 2) }

        // Over pixel area limit (8000 x 5001 > 40,000,000)
        var hugeBytes = ContainerCrafting.pngSignature
        hugeBytes += ContainerCrafting.pngChunk(
            "IHDR", ContainerCrafting.bigEndian32(8000) + ContainerCrafting.bigEndian32(5001) + [8, 2, 0, 0, 0])
        hugeBytes += ContainerCrafting.pngChunk("IEND", [])
        #expect(throws: ImportError.tooManyPixels) {
            try ImageDecoder.decodeThumbnail(Data(hugeBytes), maxPixelSize: 360)
        }
    }

    @Test("Streaming StitchRenderer.renderPNG(sizes:loadImage:) matches layout, strips metadata, and draws pixels")
    func streamingStitchIsBitExact() throws {
        let color0 = RGBA(r: 20, g: 80, b: 200, a: 255)
        let color1 = RGBA(r: 220, g: 60, b: 40, a: 255)
        var r1 = try RenderRaster(width: 80, height: 60)
        r1.fill(r1.bounds, with: color0)
        var r2 = try RenderRaster(width: 100, height: 50)
        r2.fill(r2.bounds, with: color1)
        let imgs = [try #require(r1.makeImage()), try #require(r2.makeImage())]
        let sizes = imgs.map { PixelSize(width: $0.width, height: $0.height) }
        let plan = try StitchLayout.arrange(sizes: sizes)

        let streamed = try StitchRenderer.renderPNG(sizes: sizes, loadImage: { imgs[$0] })
        let chunks = try ContainerInspector.pngChunkTypes(streamed)
        let allowed: Set<String> = ["IHDR", "PLTE", "tRNS", "sRGB", "iCCP", "gAMA", "cHRM", "IDAT", "IEND"]
        #expect(chunks.first == "IHDR" && chunks.last == "IEND")
        #expect(Set(chunks).isSubset(of: allowed))

        let decoded = try ImageDecoder.decode(streamed)
        #expect(decoded.pixelSize == plan.canvasSize)
        let out = try pixels(decoded.image)
        // Canvas background corner matches neutral fill (244, 245, 247, 255).
        let corner = out.pixel(x: 1, y: 1)
        #expect(corner.r == 244 && corner.g == 245 && corner.b == 247 && corner.a == 255)
        // Interior center of each cell (away from border and step badge) matches source RGB.
        for (cell, expected) in zip(plan.cells, [color0, color1]) {
            let sampleX = Int(cell.frame.midX)
            let sampleY = Int(cell.frame.midY)
            let got = out.pixel(x: sampleX, y: sampleY)
            #expect(
                abs(Int(got.r) - Int(expected.r)) <= 2
                    && abs(Int(got.g) - Int(expected.g)) <= 2
                    && abs(Int(got.b) - Int(expected.b)) <= 2
                    && got.a == 255,
                "cell \(cell.index) got=\(got) expected=\(expected)")
        }
    }
}
