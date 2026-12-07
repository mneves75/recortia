import Accelerate.vImage
import CoreGraphics
import Darwin
import Domain
import Foundation

import var zlib.Z_BUF_ERROR
import var zlib.Z_NO_FLUSH
import var zlib.Z_OK
import var zlib.Z_STREAM_END
import func zlib.inflate
import func zlib.inflateEnd
import func zlib.inflateInit2_
import struct zlib.z_stream
import func zlib.zlibVersion

/// Single-pass validated PNG decoder for standard non-interlaced 8-bit sRGB images (color types
/// 2 RGB, 3 Palette without tRNS, 6 RGBA) with no color-management/orientation/transparency overrides.
/// Inflates once with zlib (verifying header, exact byte count, inflation-bomb ceiling, and
/// Adler-32), unfilters scanlines, and writes directly into the canonical sRGB premultiplied RGBA8
/// raster, bypassing the redundant verify-pass + decodable-copy + ImageIO decode.
enum DecodePNGDirect {
    static func decodeIfEligible(
        _ data: Data, layout: DecodePNGStructure.Layout
    ) throws(ImportError) -> DecodedImage? {
        guard !layout.header.isAnimated, !layout.interlaced, layout.bitDepth == 8,
            !layout.hasColorOrTransparencyOverride
        else { return nil }

        let bpp: Int
        switch layout.colorType {
        case 2: bpp = 3
        case 3:
            guard layout.palettePayload != nil else { return nil }
            bpp = 1
        case 6: bpp = 4
        default: return nil
        }

        let size = layout.header.pixelSize
        let width = size.width
        let height = size.height
        guard let expected = DecodePNGStructure.expectedInflatedSize(layout),
            let outBytes = RenderRaster.byteCount(width: width, height: height)
        else { throw ImportError.invalidDimensions }

        let totalInput = layout.imageData.reduce(0) { $0 + $1.count }
        guard totalInput >= 6 else { throw ImportError.corrupt }

        let reader = DecodeByteReader(data: data)
        func logicalByte(_ index: Int) -> UInt8 {
            var remaining = index
            for range in layout.imageData {
                if remaining < range.count { return reader.byte(range.lowerBound + remaining) }
                remaining -= range.count
            }
            return 0
        }
        let cmf = Int(logicalByte(0))
        let flg = Int(logicalByte(1))
        guard cmf & 0x0F == 8, cmf >> 4 <= 7, (cmf << 8 | flg) % 31 == 0, flg & 0x20 == 0 else {
            throw ImportError.corrupt
        }

        var paletteCount = 0
        var paletteLUT = [UInt32](repeating: 0, count: 256)
        if layout.colorType == 3, let plte = layout.palettePayload {
            paletteCount = plte.count / 3
            for i in 0..<paletteCount {
                let p = plte.lowerBound + i * 3
                let r = UInt32(reader.byte(p))
                let g = UInt32(reader.byte(p + 1))
                let b = UInt32(reader.byte(p + 2))
                paletteLUT[i] = r | (g << 8) | (b << 16) | 0xFF00_0000
            }
        }

        let srcRowBytes = width * bpp
        let stride = 1 + srcRowBytes
        let stripCap = max(stride, min(expected, 256 * 1024))
        var stripBuf = unsafe [UInt8](unsafeUninitializedCapacity: stripCap) { _, count in
            count = stripCap
        }
        var prevRow = [UInt8](repeating: 0, count: srcRowBytes)

        guard let outRawMem = unsafe malloc(outBytes) else { throw ImportError.corrupt }
        var ownershipTransferred = false
        defer { if !ownershipTransferred { unsafe free(outRawMem) } }
        let outBase = unsafe outRawMem.assumingMemoryBound(to: UInt8.self)
        let ok: Bool = try { () throws(ImportError) -> Bool in
            var stream = unsafe z_stream()
            return try withUnsafeMutablePointer(to: &stream) { strm throws(ImportError) in
                let initStatus = unsafe inflateInit2_(
                    strm, 15, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
                guard initStatus == Z_OK else { throw ImportError.corrupt }
                defer { _ = unsafe inflateEnd(strm) }

                var totalInflated = 0
                var buffered = 0
                var rowIndex = 0
                var streamEnded = false
                var dummyByte: UInt8 = 0

                return try unsafe data.withUnsafeBytes { dataRaw throws(ImportError) in
                    guard let dataBase = unsafe dataRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        throw ImportError.corrupt
                    }
                    return try stripBuf.withUnsafeMutableBufferPointer { stripPtr throws(ImportError) in
                        guard let sBase = stripPtr.baseAddress else { throw ImportError.corrupt }
                        return try prevRow.withUnsafeMutableBufferPointer { prevPtr throws(ImportError) in
                            guard let pBase = prevPtr.baseAddress else { throw ImportError.corrupt }
                            return try paletteLUT.withUnsafeBufferPointer { lutBuf throws(ImportError) in
                                guard let lutPtr = lutBuf.baseAddress else { throw ImportError.corrupt }

                                for range in layout.imageData {
                                    if range.isEmpty { continue }
                                    if streamEnded { throw ImportError.corrupt }
                                    var offset = range.lowerBound
                                    while offset < range.upperBound {
                                        let chunkIn = min(range.upperBound - offset, 1 << 30)
                                        unsafe strm.pointee.next_in = UnsafeMutablePointer(mutating: dataBase + offset)
                                        unsafe strm.pointee.avail_in = UInt32(chunkIn)
                                        offset += chunkIn

                                        while unsafe strm.pointee.avail_in > 0 {
                                            if streamEnded { throw ImportError.corrupt }
                                            let maxWrite = min(stripCap - buffered, expected - totalInflated)
                                            if maxWrite == 0 {
                                                let status = withUnsafeMutablePointer(to: &dummyByte) { dPtr in
                                                    unsafe strm.pointee.next_out = dPtr
                                                    unsafe strm.pointee.avail_out = 1
                                                    return unsafe inflate(strm, Z_NO_FLUSH)
                                                }
                                                if unsafe strm.pointee.avail_out == 0 {
                                                    // Inflation bomb: stream attempts to expand past `expected`.
                                                    throw ImportError.corrupt
                                                }
                                                if status == Z_STREAM_END {
                                                    streamEnded = true
                                                } else if status != Z_OK && status != Z_BUF_ERROR {
                                                    throw ImportError.corrupt
                                                }
                                            } else {
                                                unsafe strm.pointee.next_out = sBase + buffered
                                                unsafe strm.pointee.avail_out = UInt32(maxWrite)
                                                let status = unsafe inflate(strm, Z_NO_FLUSH)
                                                let produced = maxWrite - Int(unsafe strm.pointee.avail_out)
                                                buffered += produced
                                                totalInflated += produced
                                                if status == Z_STREAM_END {
                                                    streamEnded = true
                                                } else if status != Z_OK && status != Z_BUF_ERROR {
                                                    throw ImportError.corrupt
                                                }
                                            }

                                            var consumed = 0
                                            var currentPrev = unsafe pBase
                                            while buffered - consumed >= stride {
                                                guard rowIndex < height else { throw ImportError.corrupt }
                                                let rowStart = unsafe sBase + consumed
                                                let filter = unsafe rowStart[0]
                                                let payload = unsafe rowStart + 1
                                                guard
                                                    unsafe unfilterRow(
                                                        filter: filter, row: payload, prev: currentPrev,
                                                        byteCount: srcRowBytes, bpp: bpp)
                                                else { throw ImportError.corrupt }
                                                let dstRow = unsafe outBase + rowIndex * width * 4
                                                switch layout.colorType {
                                                case 3:
                                                    guard
                                                        unsafe expandPaletteRow(
                                                            payload, count: width, paletteCount: paletteCount,
                                                            lut: lutPtr, into: dstRow)
                                                    else { throw ImportError.corrupt }
                                                case 2:
                                                    unsafe expandRGB24Row(payload, width: width, into: dstRow)
                                                case 6:
                                                    unsafe expandRGBARow(payload, width: width, into: dstRow)
                                                default:
                                                    throw ImportError.corrupt
                                                }
                                                unsafe currentPrev = payload
                                                consumed += stride
                                                rowIndex += 1
                                            }
                                            if consumed > 0 {
                                                _ = unsafe memcpy(pBase, currentPrev, srcRowBytes)
                                                let remaining = buffered - consumed
                                                if remaining > 0 {
                                                    _ = unsafe memmove(sBase, sBase + consumed, remaining)
                                                }
                                                buffered = remaining
                                            }
                                        }
                                    }
                                }
                                return streamEnded && totalInflated == expected && rowIndex == height && buffered == 0
                            }
                        }
                    }
                }
            }
        }()

        guard ok else { throw ImportError.corrupt }
        ownershipTransferred = true
        let outData = unsafe Data(bytesNoCopy: outRawMem, count: outBytes, deallocator: .free)
        guard let space = RenderRaster.colorSpace,
            let provider = CGDataProvider(data: outData as CFData),
            // `decode: nil` passes no pointer.
            let image = unsafe CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: RenderRaster.bitmapInfo), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ImportError.corrupt }
        return DecodedImage(image: image)
    }

    private static func unfilterRow(
        filter: UInt8, row: UnsafeMutablePointer<UInt8>, prev: UnsafePointer<UInt8>, byteCount: Int, bpp: Int
    ) -> Bool {
        switch filter {
        case 0:
            return true
        case 1:
            for i in bpp..<byteCount {
                unsafe row[i] = unsafe row[i] &+ row[i - bpp]
            }
            return true
        case 2:
            var i = 0
            while i + 32 <= byteCount {
                let cur = unsafe UnsafeRawPointer(row + i).loadUnaligned(as: SIMD32<UInt8>.self)
                let up = unsafe UnsafeRawPointer(prev + i).loadUnaligned(as: SIMD32<UInt8>.self)
                let sum = cur &+ up
                withUnsafeBytes(of: sum) { raw in
                    if let base = raw.baseAddress { _ = unsafe memcpy(row + i, base, 32) }
                }
                i += 32
            }
            while i + 16 <= byteCount {
                let cur = unsafe UnsafeRawPointer(row + i).loadUnaligned(as: SIMD16<UInt8>.self)
                let up = unsafe UnsafeRawPointer(prev + i).loadUnaligned(as: SIMD16<UInt8>.self)
                let sum = cur &+ up
                withUnsafeBytes(of: sum) { raw in
                    if let base = raw.baseAddress { _ = unsafe memcpy(row + i, base, 16) }
                }
                i += 16
            }
            while i < byteCount {
                unsafe row[i] = unsafe row[i] &+ prev[i]
                i += 1
            }
            return true
        case 3:
            for i in 0..<bpp {
                unsafe row[i] = unsafe row[i] &+ (prev[i] >> 1)
            }
            for i in bpp..<byteCount {
                let avg = (Int(unsafe row[i - bpp]) + Int(unsafe prev[i])) >> 1
                unsafe row[i] = unsafe row[i] &+ UInt8(truncatingIfNeeded: avg)
            }
            return true
        case 4:
            for i in 0..<bpp {
                unsafe row[i] = unsafe row[i] &+ prev[i]
            }
            for i in bpp..<byteCount {
                let a = Int(unsafe row[i - bpp])
                let b = Int(unsafe prev[i])
                let c = Int(unsafe prev[i - bpp])
                let p = a + b - c
                let pa = abs(p - a)
                let pb = abs(p - b)
                let pc = abs(p - c)
                let predictor: UInt8
                if pa <= pb && pa <= pc {
                    predictor = UInt8(truncatingIfNeeded: a)
                } else if pb <= pc {
                    predictor = UInt8(truncatingIfNeeded: b)
                } else {
                    predictor = UInt8(truncatingIfNeeded: c)
                }
                unsafe row[i] = unsafe row[i] &+ predictor
            }
            return true
        default:
            return false
        }
    }

    private static func expandPaletteRow(
        _ indices: UnsafePointer<UInt8>, count: Int, paletteCount: Int, lut: UnsafePointer<UInt32>,
        into dst: UnsafeMutablePointer<UInt8>
    ) -> Bool {
        if paletteCount < 256 {
            let limit = UInt8(paletteCount)
            let limitVec = SIMD16<UInt8>(repeating: limit)
            var i = 0
            while i + 16 <= count {
                let vec = unsafe UnsafeRawPointer(indices + i).loadUnaligned(as: SIMD16<UInt8>.self)
                if any(vec .>= limitVec) { return false }
                i += 16
            }
            while i < count {
                if unsafe indices[i] >= limit { return false }
                i += 1
            }
        }
        let dstRaw = UnsafeMutableRawPointer(dst)
        var i = 0
        while i + 4 <= count {
            let p0 = unsafe lut[Int(indices[i])].littleEndian
            let p1 = unsafe lut[Int(indices[i + 1])].littleEndian
            let p2 = unsafe lut[Int(indices[i + 2])].littleEndian
            let p3 = unsafe lut[Int(indices[i + 3])].littleEndian
            unsafe dstRaw.storeBytes(of: p0, toByteOffset: i * 4, as: UInt32.self)
            unsafe dstRaw.storeBytes(of: p1, toByteOffset: (i + 1) * 4, as: UInt32.self)
            unsafe dstRaw.storeBytes(of: p2, toByteOffset: (i + 2) * 4, as: UInt32.self)
            unsafe dstRaw.storeBytes(of: p3, toByteOffset: (i + 3) * 4, as: UInt32.self)
            i += 4
        }
        while i < count {
            let p = unsafe lut[Int(indices[i])].littleEndian
            unsafe dstRaw.storeBytes(of: p, toByteOffset: i * 4, as: UInt32.self)
            i += 1
        }
        return true
    }

    private static func expandRGB24Row(
        _ rgb: UnsafePointer<UInt8>, width: Int, into dst: UnsafeMutablePointer<UInt8>
    ) {
        if width >= 16 {
            var srcBuf = unsafe vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: rgb), height: 1, width: vImagePixelCount(width),
                rowBytes: width * 3)
            var dstBuf = unsafe vImage_Buffer(
                data: dst, height: 1, width: vImagePixelCount(width), rowBytes: width * 4)
            let err = unsafe vImageConvert_RGB888toRGBA8888(
                &srcBuf, nil, 255, &dstBuf, false, vImage_Flags(kvImageNoFlags))
            if err == kvImageNoError { return }
        }
        var s = 0
        var d = 0
        for _ in 0..<width {
            unsafe dst[d] = unsafe rgb[s]
            unsafe dst[d + 1] = unsafe rgb[s + 1]
            unsafe dst[d + 2] = unsafe rgb[s + 2]
            unsafe dst[d + 3] = 255
            s += 3
            d += 4
        }
    }

    private static func expandRGBARow(
        _ rgba: UnsafePointer<UInt8>, width: Int, into dst: UnsafeMutablePointer<UInt8>
    ) {
        let byteCount = width * 4
        let raw = unsafe UnsafeRawBufferPointer(start: rgba, count: byteCount)
        let bothOpaqueMask: UInt64 = 0xFF00_0000_FF00_0000
        var i = 0
        var allOpaque = true
        while i + 8 <= byteCount {
            let w = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
            if (w & bothOpaqueMask) != bothOpaqueMask {
                allOpaque = false
                break
            }
            i += 8
        }
        if allOpaque, i + 3 < byteCount, unsafe raw[i + 3] != 255 {
            allOpaque = false
        }
        if allOpaque {
            _ = unsafe memcpy(dst, rgba, byteCount)
            return
        }
        for p in 0..<width {
            let off = p * 4
            let a = Int(unsafe rgba[off + 3])
            if a == 255 {
                unsafe dst[off] = unsafe rgba[off]
                unsafe dst[off + 1] = unsafe rgba[off + 1]
                unsafe dst[off + 2] = unsafe rgba[off + 2]
                unsafe dst[off + 3] = 255
            } else if a == 0 {
                unsafe dst[off] = 0
                unsafe dst[off + 1] = 0
                unsafe dst[off + 2] = 0
                unsafe dst[off + 3] = 0
            } else {
                unsafe dst[off] = UInt8((Int(unsafe rgba[off]) * a + 127) / 255)
                unsafe dst[off + 1] = UInt8((Int(unsafe rgba[off + 1]) * a + 127) / 255)
                unsafe dst[off + 2] = UInt8((Int(unsafe rgba[off + 2]) * a + 127) / 255)
                unsafe dst[off + 3] = UInt8(a)
            }
        }
    }
}
