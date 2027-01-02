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
        guard let prepared = try prepare(data, layout: layout) else { return nil }
        let width = prepared.context.width
        let height = prepared.context.height
        return try unsafe runDirectDecode(
            data: data, imageData: layout.imageData, prepared: prepared, width: width, height: height
        ) {
            outBase, body throws(ImportError) in
            try unsafe body(unsafe RowSink.full(outBase))
        }
    }

    /// Single-pass validated streaming PNG thumbnail decoder for the same eligible 8-bit sRGB
    /// images as `decodeIfEligible`. Inflates, verifies Adler-32/exact size/inflation-bomb cap/
    /// filter bytes/palette indices, and box-averages scanlines straight into a small
    /// `targetWidth × targetHeight` raster (~580 KiB peak for a 5K PNG vs ~59 MiB full decode).
    static func decodeThumbnailIfEligible(
        _ data: Data, layout: DecodePNGStructure.Layout, maxPixelSize: Int
    ) throws(ImportError) -> DecodedImage? {
        guard maxPixelSize > 0, let prepared = try prepare(data, layout: layout) else { return nil }
        let width = prepared.context.width
        let height = prepared.context.height
        let maxSide = max(width, height)
        if maxSide <= maxPixelSize {
            return try decodeIfEligible(data, layout: layout)
        }
        let scale = Double(maxPixelSize) / Double(maxSide)
        let targetWidth = min(width, min(maxPixelSize, max(1, Int((Double(width) * scale).rounded()))))
        let targetHeight = min(height, min(maxPixelSize, max(1, Int((Double(height) * scale).rounded()))))
        var accumulator = ThumbnailAccumulator(
            srcWidth: width, srcHeight: height, targetWidth: targetWidth, targetHeight: targetHeight)
        let decoded = try unsafe runDirectDecode(
            data: data, imageData: layout.imageData, prepared: prepared, width: targetWidth, height: targetHeight
        ) { outBase, body throws(ImportError) in
            let ok = try withUnsafeMutablePointer(to: &accumulator) { accPtr throws(ImportError) in
                try unsafe body(unsafe RowSink.thumbnail(outBase, accPtr))
            }
            return ok && accumulator.targetRow == targetHeight
        }
        return decoded
    }

    private static func runDirectDecode(
        data: Data, imageData: [Range<Int>], prepared: PreparedDecode, width: Int, height: Int,
        invoke: (
            UnsafeMutablePointer<UInt8>,
            (RowSink) throws(ImportError) -> Bool
        ) throws(ImportError) -> Bool
    ) throws(ImportError) -> DecodedImage {
        guard let outBytes = RenderRaster.byteCount(width: width, height: height) else {
            throw ImportError.invalidDimensions
        }

        let stripBase = UnsafeMutablePointer<UInt8>.allocate(capacity: prepared.context.stripCap)
        defer { unsafe stripBase.deallocate() }
        var prevRow = [UInt8](repeating: 0, count: prepared.context.srcRowBytes)

        guard let outRawMem = unsafe malloc(outBytes) else { throw ImportError.corrupt }
        var ownershipTransferred = false
        defer { if !ownershipTransferred { unsafe free(outRawMem) } }
        let outBase = unsafe outRawMem.assumingMemoryBound(to: UInt8.self)

        let ok = try unsafe invoke(outBase) { sink throws(ImportError) in
            try unsafe runInflatePipeline(
                data: data, imageData: imageData, context: prepared.context,
                stripBase: stripBase, prevRow: &prevRow, paletteLUT: prepared.paletteLUT,
                sink: sink)
        }

        guard ok else { throw ImportError.corrupt }
        ownershipTransferred = true
        return try unsafe wrapCanonicalRGBA(outRawMem, byteCount: outBytes, width: width, height: height)
    }

    private struct PreparedDecode {
        let context: DecodeStreamContext
        let paletteLUT: [UInt32]
    }

    private static func prepare(
        _ data: Data, layout: DecodePNGStructure.Layout
    ) throws(ImportError) -> PreparedDecode? {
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
        guard let expected = DecodePNGStructure.expectedInflatedSize(layout) else {
            throw ImportError.invalidDimensions
        }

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
        let stripCap = max(stride, min(expected, 1024 * 1024))
        let context = DecodeStreamContext(
            colorType: layout.colorType, width: width, height: height, bpp: bpp,
            srcRowBytes: srcRowBytes, stride: stride, stripCap: stripCap, expected: expected,
            paletteCount: paletteCount)
        return PreparedDecode(context: context, paletteLUT: paletteLUT)
    }

    private static func wrapCanonicalRGBA(
        _ outRawMem: UnsafeMutableRawPointer, byteCount: Int, width: Int, height: Int
    ) throws(ImportError) -> DecodedImage {
        let outData = unsafe Data(bytesNoCopy: outRawMem, count: byteCount, deallocator: .free)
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

    @unsafe private enum RowSink {
        case full(UnsafeMutablePointer<UInt8>)
        case thumbnail(UnsafeMutablePointer<UInt8>, UnsafeMutablePointer<ThumbnailAccumulator>)
    }

    private struct ThumbnailAccumulator {
        let srcWidth: Int
        let srcHeight: Int
        let targetWidth: Int
        let targetHeight: Int
        let xEnd: [Int]
        var rowAccum: [UInt64]
        var targetRow = 0
        var bandStart = 0
        var nextRowBoundary: Int

        init(srcWidth: Int, srcHeight: Int, targetWidth: Int, targetHeight: Int) {
            self.srcWidth = srcWidth
            self.srcHeight = srcHeight
            self.targetWidth = targetWidth
            self.targetHeight = targetHeight
            self.xEnd = (0..<targetWidth).map { tx in ((tx + 1) * srcWidth) / targetWidth }
            self.rowAccum = [UInt64](repeating: 0, count: targetWidth * 4)
            self.nextRowBoundary = srcHeight / targetHeight
        }

        mutating func consumeRow(
            _ payload: UnsafePointer<UInt8>, rowIndex: Int, colorType: Int,
            paletteCount: Int, lut: UnsafePointer<UInt32>, dstBase: UnsafeMutablePointer<UInt8>
        ) -> Bool {
            guard targetRow < targetHeight else { return false }
            let ok = unsafe accumulate(
                payload, colorType: colorType, paletteCount: paletteCount, lut: lut)
            guard ok else { return false }
            if rowIndex + 1 == nextRowBoundary {
                let rowSpan = UInt64(nextRowBoundary - bandStart)
                let dstRow = unsafe dstBase + targetRow * targetWidth * 4
                var xStart = 0
                for tx in 0..<targetWidth {
                    let sourceColumnEnd = xEnd[tx]
                    let count = UInt64(sourceColumnEnd - xStart) * rowSpan
                    let half = count >> 1
                    let base = tx * 4
                    unsafe dstRow[base] = UInt8((rowAccum[base] + half) / count)
                    unsafe dstRow[base + 1] = UInt8((rowAccum[base + 1] + half) / count)
                    unsafe dstRow[base + 2] = UInt8((rowAccum[base + 2] + half) / count)
                    unsafe dstRow[base + 3] = UInt8((rowAccum[base + 3] + half) / count)
                    rowAccum[base] = 0
                    rowAccum[base + 1] = 0
                    rowAccum[base + 2] = 0
                    rowAccum[base + 3] = 0
                    xStart = sourceColumnEnd
                }
                targetRow += 1
                bandStart = nextRowBoundary
                nextRowBoundary = targetRow < targetHeight ? ((targetRow + 1) * srcHeight) / targetHeight : srcHeight
            }
            return true
        }

        private mutating func accumulate(
            _ payload: UnsafePointer<UInt8>, colorType: Int, paletteCount: Int, lut: UnsafePointer<UInt32>
        ) -> Bool {
            if colorType == 3, paletteCount < 256 {
                let limit = UInt8(paletteCount)
                let limitVec = SIMD16<UInt8>(repeating: limit)
                var i = 0
                while i + 16 <= srcWidth {
                    let vec = unsafe UnsafeRawPointer(payload + i).loadUnaligned(as: SIMD16<UInt8>.self)
                    if any(vec .>= limitVec) { return false }
                    i &+= 16
                }
                while i < srcWidth {
                    if unsafe payload[i] >= limit { return false }
                    i &+= 1
                }
            }
            let targetWidth = self.targetWidth
            return xEnd.withUnsafeBufferPointer { xEndBuf in
                rowAccum.withUnsafeMutableBufferPointer { accBuf in
                    guard let xEndPtr = xEndBuf.baseAddress, let accPtr = accBuf.baseAddress else { return false }
                    var xStart = 0
                    switch colorType {
                    case 2:
                        for tx in 0..<targetWidth {
                            let sourceColumnEnd = unsafe xEndPtr[tx]
                            var r: UInt32 = 0
                            var g: UInt32 = 0
                            var b: UInt32 = 0
                            var off = xStart &* 3
                            let endOff = sourceColumnEnd &* 3
                            while off < endOff {
                                r &+= UInt32(unsafe payload[off])
                                g &+= UInt32(unsafe payload[off &+ 1])
                                b &+= UInt32(unsafe payload[off &+ 2])
                                off &+= 3
                            }
                            let base = tx &* 4
                            unsafe accPtr[base] &+= UInt64(r)
                            unsafe accPtr[base &+ 1] &+= UInt64(g)
                            unsafe accPtr[base &+ 2] &+= UInt64(b)
                            unsafe accPtr[base &+ 3] &+= UInt64(sourceColumnEnd - xStart) &* 255
                            xStart = sourceColumnEnd
                        }
                        return true
                    case 3:
                        for tx in 0..<targetWidth {
                            let sourceColumnEnd = unsafe xEndPtr[tx]
                            var r: UInt32 = 0
                            var g: UInt32 = 0
                            var b: UInt32 = 0
                            var x = xStart
                            while x < sourceColumnEnd {
                                let px = unsafe lut[Int(payload[x])]
                                r &+= px & 0xFF
                                g &+= (px &>> 8) & 0xFF
                                b &+= (px &>> 16) & 0xFF
                                x &+= 1
                            }
                            let base = tx &* 4
                            unsafe accPtr[base] &+= UInt64(r)
                            unsafe accPtr[base &+ 1] &+= UInt64(g)
                            unsafe accPtr[base &+ 2] &+= UInt64(b)
                            unsafe accPtr[base &+ 3] &+= UInt64(sourceColumnEnd - xStart) &* 255
                            xStart = sourceColumnEnd
                        }
                        return true
                    case 6:
                        for tx in 0..<targetWidth {
                            let sourceColumnEnd = unsafe xEndPtr[tx]
                            var r: UInt32 = 0
                            var g: UInt32 = 0
                            var b: UInt32 = 0
                            var aSum: UInt32 = 0
                            var off = xStart &* 4
                            let endOff = sourceColumnEnd &* 4
                            while off < endOff {
                                let a = UInt32(unsafe payload[off &+ 3])
                                if a == 255 {
                                    r &+= UInt32(unsafe payload[off])
                                    g &+= UInt32(unsafe payload[off &+ 1])
                                    b &+= UInt32(unsafe payload[off &+ 2])
                                    aSum &+= 255
                                } else if a > 0 {
                                    let tr = UInt32(unsafe payload[off]) &* a &+ 128
                                    let tg = UInt32(unsafe payload[off &+ 1]) &* a &+ 128
                                    let tb = UInt32(unsafe payload[off &+ 2]) &* a &+ 128
                                    r &+= (tr &+ (tr &>> 8)) &>> 8
                                    g &+= (tg &+ (tg &>> 8)) &>> 8
                                    b &+= (tb &+ (tb &>> 8)) &>> 8
                                    aSum &+= a
                                }
                                off &+= 4
                            }
                            let base = tx &* 4
                            unsafe accPtr[base] &+= UInt64(r)
                            unsafe accPtr[base &+ 1] &+= UInt64(g)
                            unsafe accPtr[base &+ 2] &+= UInt64(b)
                            unsafe accPtr[base &+ 3] &+= UInt64(aSum)
                            xStart = sourceColumnEnd
                        }
                        return true
                    default:
                        return false
                    }
                }
            }
        }
    }

    private struct DecodeStreamContext {
        let colorType: Int
        let width: Int
        let height: Int
        let bpp: Int
        let srcRowBytes: Int
        let stride: Int
        let stripCap: Int
        let expected: Int
        let paletteCount: Int
    }

    private struct DecodeStreamProgress {
        var totalInflated = 0
        var buffered = 0
        var rowIndex = 0
        var streamEnded = false
    }

    private static func runInflatePipeline(
        data: Data, imageData: [Range<Int>], context: DecodeStreamContext,
        stripBase: UnsafeMutablePointer<UInt8>, prevRow: inout [UInt8], paletteLUT: [UInt32], sink: RowSink
    ) throws(ImportError) -> Bool {
        var stream = unsafe z_stream()
        return try withUnsafeMutablePointer(to: &stream) { strm throws(ImportError) in
            let initStatus = unsafe inflateInit2_(
                strm, 15, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else { throw ImportError.corrupt }
            defer { _ = unsafe inflateEnd(strm) }

            return try unsafe data.withUnsafeBytes { dataRaw throws(ImportError) in
                guard let dataBase = unsafe dataRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    throw ImportError.corrupt
                }
                return try prevRow.withUnsafeMutableBufferPointer { prevPtr throws(ImportError) in
                    guard let pBase = prevPtr.baseAddress else { throw ImportError.corrupt }
                    return try paletteLUT.withUnsafeBufferPointer { lutBuf throws(ImportError) in
                        guard let lutPtr = lutBuf.baseAddress else { throw ImportError.corrupt }
                        var progress = DecodeStreamProgress()
                        for range in imageData where !range.isEmpty {
                            if progress.streamEnded { throw ImportError.corrupt }
                            try unsafe feedIDATRange(
                                range, dataBase: dataBase, strm: strm, context: context,
                                stripBase: stripBase, pBase: pBase, lutPtr: lutPtr, sink: sink,
                                progress: &progress)
                        }
                        return progress.streamEnded && progress.totalInflated == context.expected
                            && progress.rowIndex == context.height && progress.buffered == 0
                    }
                }
            }
        }
    }

    private static func feedIDATRange(
        _ range: Range<Int>, dataBase: UnsafePointer<UInt8>, strm: UnsafeMutablePointer<z_stream>,
        context: DecodeStreamContext, stripBase: UnsafeMutablePointer<UInt8>,
        pBase: UnsafePointer<UInt8>, lutPtr: UnsafePointer<UInt32>, sink: RowSink,
        progress: inout DecodeStreamProgress
    ) throws(ImportError) {
        let mutablePrev = unsafe UnsafeMutablePointer(mutating: pBase)
        var offset = range.lowerBound
        var dummyByte: UInt8 = 0
        while offset < range.upperBound {
            let chunkIn = min(range.upperBound - offset, 1 << 30)
            unsafe strm.pointee.next_in = UnsafeMutablePointer(mutating: dataBase + offset)
            unsafe strm.pointee.avail_in = UInt32(chunkIn)
            offset += chunkIn

            while unsafe strm.pointee.avail_in > 0 {
                if progress.streamEnded { throw ImportError.corrupt }
                let maxWrite = min(context.stripCap - progress.buffered, context.expected - progress.totalInflated)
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
                    try applyInflateStatus(status, streamEnded: &progress.streamEnded)
                } else {
                    unsafe strm.pointee.next_out = stripBase + progress.buffered
                    unsafe strm.pointee.avail_out = UInt32(maxWrite)
                    let status = unsafe inflate(strm, Z_NO_FLUSH)
                    let produced = maxWrite - Int(unsafe strm.pointee.avail_out)
                    progress.buffered += produced
                    progress.totalInflated += produced
                    try applyInflateStatus(status, streamEnded: &progress.streamEnded)
                }
                try unsafe drainBufferedRows(
                    context: context, stripBase: stripBase, pBase: mutablePrev,
                    lutPtr: lutPtr, sink: sink, progress: &progress)
            }
        }
    }

    @inline(__always)
    private static func applyInflateStatus(_ status: Int32, streamEnded: inout Bool) throws(ImportError) {
        if status == Z_STREAM_END {
            streamEnded = true
        } else if status != Z_OK && status != Z_BUF_ERROR {
            throw ImportError.corrupt
        }
    }

    private static func drainBufferedRows(
        context: DecodeStreamContext, stripBase: UnsafeMutablePointer<UInt8>,
        pBase: UnsafeMutablePointer<UInt8>, lutPtr: UnsafePointer<UInt32>, sink: RowSink,
        progress: inout DecodeStreamProgress
    ) throws(ImportError) {
        let readyRows = progress.buffered / context.stride
        guard readyRows > 0 else { return }
        guard progress.rowIndex + readyRows <= context.height else { throw ImportError.corrupt }

        // Batch RGB24 full-decode rows through one multi-row `vImageConvert_RGB888toRGBA8888` call.
        if case .full(let outBase) = unsafe sink, context.colorType == 2 {
            var currentPrev = unsafe pBase
            for r in 0..<readyRows {
                let rowStart = unsafe stripBase + r * context.stride
                let filter = unsafe rowStart[0]
                let payload = unsafe rowStart + 1
                guard
                    unsafe unfilterRow(
                        filter: filter, row: payload, prev: currentPrev,
                        byteCount: context.srcRowBytes, bpp: context.bpp)
                else { throw ImportError.corrupt }
                unsafe currentPrev = payload
            }
            let dstStart = unsafe outBase + progress.rowIndex * context.width * 4
            var srcBuf = unsafe vImage_Buffer(
                data: stripBase + 1, height: vImagePixelCount(readyRows),
                width: vImagePixelCount(context.width), rowBytes: context.stride)
            var dstBuf = unsafe vImage_Buffer(
                data: dstStart, height: vImagePixelCount(readyRows),
                width: vImagePixelCount(context.width), rowBytes: context.width * 4)
            let err = unsafe vImageConvert_RGB888toRGBA8888(
                &srcBuf, nil, 255, &dstBuf, false, vImage_Flags(kvImageNoFlags))
            if err != kvImageNoError {
                for r in 0..<readyRows {
                    unsafe expandRGB24Row(
                        stripBase + r * context.stride + 1, width: context.width,
                        into: dstStart + r * context.width * 4)
                }
            }
            let consumed = readyRows * context.stride
            _ = unsafe memcpy(pBase, currentPrev, context.srcRowBytes)
            let remaining = progress.buffered - consumed
            if remaining > 0 { _ = unsafe memmove(stripBase, stripBase + consumed, remaining) }
            progress.buffered = remaining
            progress.rowIndex += readyRows
            return
        }

        var consumed = 0
        var currentPrev = unsafe pBase
        while progress.buffered - consumed >= context.stride {
            guard progress.rowIndex < context.height else { throw ImportError.corrupt }
            let rowStart = unsafe stripBase + consumed
            let filter = unsafe rowStart[0]
            let payload = unsafe rowStart + 1
            guard
                unsafe unfilterRow(
                    filter: filter, row: payload, prev: currentPrev,
                    byteCount: context.srcRowBytes, bpp: context.bpp)
            else { throw ImportError.corrupt }
            switch unsafe sink {
            case .full(let outBase):
                let dstRow = unsafe outBase + progress.rowIndex * context.width * 4
                switch context.colorType {
                case 3:
                    guard
                        unsafe expandPaletteRow(
                            payload, count: context.width, paletteCount: context.paletteCount,
                            lut: lutPtr, into: dstRow)
                    else { throw ImportError.corrupt }
                case 2:
                    unsafe expandRGB24Row(payload, width: context.width, into: dstRow)
                case 6:
                    unsafe expandRGBARow(payload, width: context.width, into: dstRow)
                default:
                    throw ImportError.corrupt
                }
            case .thumbnail(let dstBase, let accumulator):
                guard
                    unsafe accumulator.pointee.consumeRow(
                        payload, rowIndex: progress.rowIndex, colorType: context.colorType,
                        paletteCount: context.paletteCount, lut: lutPtr, dstBase: dstBase)
                else { throw ImportError.corrupt }
            }
            unsafe currentPrev = payload
            consumed += context.stride
            progress.rowIndex += 1
        }
        if consumed > 0 {
            _ = unsafe memcpy(pBase, currentPrev, context.srcRowBytes)
            let remaining = progress.buffered - consumed
            if remaining > 0 {
                _ = unsafe memmove(stripBase, stripBase + consumed, remaining)
            }
            progress.buffered = remaining
        }
    }

    private static func unfilterRow(
        filter: UInt8, row: UnsafeMutablePointer<UInt8>, prev: UnsafePointer<UInt8>, byteCount: Int, bpp: Int
    ) -> Bool {
        switch filter {
        case 0:
            return true
        case 1:
            unsafe unfilterSub(row, byteCount: byteCount, bpp: bpp)
            return true
        case 2:
            unsafe unfilterUp(row, prev: prev, byteCount: byteCount)
            return true
        case 3:
            unsafe unfilterAverage(row, prev: prev, byteCount: byteCount, bpp: bpp)
            return true
        case 4:
            unsafe unfilterPaeth(row, prev: prev, byteCount: byteCount, bpp: bpp)
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func unfilterSub(_ row: UnsafeMutablePointer<UInt8>, byteCount: Int, bpp: Int) {
        if bpp == 4 {
            var a0 = unsafe row[0]
            var a1 = unsafe row[1]
            var a2 = unsafe row[2]
            var a3 = unsafe row[3]
            var i = 4
            while i < byteCount {
                a0 = unsafe row[i] &+ a0
                a1 = unsafe row[i + 1] &+ a1
                a2 = unsafe row[i + 2] &+ a2
                a3 = unsafe row[i + 3] &+ a3
                unsafe row[i] = a0
                unsafe row[i + 1] = a1
                unsafe row[i + 2] = a2
                unsafe row[i + 3] = a3
                i &+= 4
            }
            return
        }
        if bpp == 3 {
            var a0 = unsafe row[0]
            var a1 = unsafe row[1]
            var a2 = unsafe row[2]
            var i = 3
            while i < byteCount {
                a0 = unsafe row[i] &+ a0
                a1 = unsafe row[i + 1] &+ a1
                a2 = unsafe row[i + 2] &+ a2
                unsafe row[i] = a0
                unsafe row[i + 1] = a1
                unsafe row[i + 2] = a2
                i &+= 3
            }
            return
        }
        var a = unsafe row[0]
        for i in 1..<byteCount {
            a = unsafe row[i] &+ a
            unsafe row[i] = a
        }
    }

    @inline(__always)
    private static func unfilterUp(
        _ row: UnsafeMutablePointer<UInt8>, prev: UnsafePointer<UInt8>, byteCount: Int
    ) {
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
    }

    @inline(__always)
    private static func unfilterAverage(
        _ row: UnsafeMutablePointer<UInt8>, prev: UnsafePointer<UInt8>, byteCount: Int, bpp: Int
    ) {
        for i in 0..<bpp {
            unsafe row[i] = unsafe row[i] &+ (prev[i] >> 1)
        }
        if bpp == 4 {
            var a = SIMD4<UInt16>(
                UInt16(unsafe row[0]), UInt16(unsafe row[1]), UInt16(unsafe row[2]), UInt16(unsafe row[3]))
            var i = 4
            while i < byteCount {
                let b = SIMD4<UInt16>(
                    UInt16(unsafe prev[i]), UInt16(unsafe prev[i &+ 1]),
                    UInt16(unsafe prev[i &+ 2]), UInt16(unsafe prev[i &+ 3]))
                let x = SIMD4<UInt16>(
                    UInt16(unsafe row[i]), UInt16(unsafe row[i &+ 1]),
                    UInt16(unsafe row[i &+ 2]), UInt16(unsafe row[i &+ 3]))
                a = (x &+ ((a &+ b) &>> 1)) & 0xFF
                unsafe row[i] = UInt8(truncatingIfNeeded: a[0])
                unsafe row[i &+ 1] = UInt8(truncatingIfNeeded: a[1])
                unsafe row[i &+ 2] = UInt8(truncatingIfNeeded: a[2])
                unsafe row[i &+ 3] = UInt8(truncatingIfNeeded: a[3])
                i &+= 4
            }
            return
        }
        if bpp == 3 {
            var a = SIMD4<UInt16>(UInt16(unsafe row[0]), UInt16(unsafe row[1]), UInt16(unsafe row[2]), 0)
            var i = 3
            while i < byteCount {
                let b = SIMD4<UInt16>(
                    UInt16(unsafe prev[i]), UInt16(unsafe prev[i &+ 1]), UInt16(unsafe prev[i &+ 2]), 0)
                let x = SIMD4<UInt16>(
                    UInt16(unsafe row[i]), UInt16(unsafe row[i &+ 1]), UInt16(unsafe row[i &+ 2]), 0)
                a = (x &+ ((a &+ b) &>> 1)) & 0xFF
                unsafe row[i] = UInt8(truncatingIfNeeded: a[0])
                unsafe row[i &+ 1] = UInt8(truncatingIfNeeded: a[1])
                unsafe row[i &+ 2] = UInt8(truncatingIfNeeded: a[2])
                i &+= 3
            }
            return
        }
        for i in bpp..<byteCount {
            let avg = (Int(unsafe row[i - bpp]) &+ Int(unsafe prev[i])) >> 1
            unsafe row[i] = unsafe row[i] &+ UInt8(truncatingIfNeeded: avg)
        }
    }

    @inline(__always)
    private static func paethPredictor(_ a: Int, _ b: Int, _ c: Int) -> UInt8 {
        let p = a &+ b &- c
        let pa = abs(p &- a)
        let pb = abs(p &- b)
        let pc = abs(p &- c)
        if pa <= pb && pa <= pc { return UInt8(truncatingIfNeeded: a) }
        return UInt8(truncatingIfNeeded: pb <= pc ? b : c)
    }

    @inline(__always)
    private static func simdAbs(_ v: SIMD4<Int16>) -> SIMD4<Int16> {
        let sign = v &>> 15
        return (v ^ sign) &- sign
    }

    @inline(__always)
    private static func paethSIMD4(_ a: SIMD4<Int16>, _ b: SIMD4<Int16>, _ c: SIMD4<Int16>) -> SIMD4<Int16> {
        let pa = simdAbs(b &- c)
        let pb = simdAbs(a &- c)
        let pc = simdAbs((a &+ b) &- (c &+ c))
        let pickBC = b.replacing(with: c, where: pc .< pb)
        return pickBC.replacing(with: a, where: (pa .<= pb) .& (pa .<= pc))
    }

    @inline(__always)
    private static func unfilterPaeth(
        _ row: UnsafeMutablePointer<UInt8>, prev: UnsafePointer<UInt8>, byteCount: Int, bpp: Int
    ) {
        for i in 0..<bpp {
            unsafe row[i] = unsafe row[i] &+ prev[i]
        }
        if bpp == 4 {
            var a = SIMD4<Int16>(
                Int16(unsafe row[0]), Int16(unsafe row[1]), Int16(unsafe row[2]), Int16(unsafe row[3]))
            var c = SIMD4<Int16>(
                Int16(unsafe prev[0]), Int16(unsafe prev[1]), Int16(unsafe prev[2]), Int16(unsafe prev[3]))
            var i = 4
            while i < byteCount {
                let b = SIMD4<Int16>(
                    Int16(unsafe prev[i]), Int16(unsafe prev[i &+ 1]),
                    Int16(unsafe prev[i &+ 2]), Int16(unsafe prev[i &+ 3]))
                let x = SIMD4<Int16>(
                    Int16(unsafe row[i]), Int16(unsafe row[i &+ 1]),
                    Int16(unsafe row[i &+ 2]), Int16(unsafe row[i &+ 3]))
                let r = (x &+ paethSIMD4(a, b, c)) & 0xFF
                unsafe row[i] = UInt8(truncatingIfNeeded: r[0])
                unsafe row[i &+ 1] = UInt8(truncatingIfNeeded: r[1])
                unsafe row[i &+ 2] = UInt8(truncatingIfNeeded: r[2])
                unsafe row[i &+ 3] = UInt8(truncatingIfNeeded: r[3])
                a = r
                c = b
                i &+= 4
            }
            return
        }
        if bpp == 3 {
            var a = SIMD4<Int16>(Int16(unsafe row[0]), Int16(unsafe row[1]), Int16(unsafe row[2]), 0)
            var c = SIMD4<Int16>(Int16(unsafe prev[0]), Int16(unsafe prev[1]), Int16(unsafe prev[2]), 0)
            var i = 3
            while i < byteCount {
                let b = SIMD4<Int16>(
                    Int16(unsafe prev[i]), Int16(unsafe prev[i &+ 1]), Int16(unsafe prev[i &+ 2]), 0)
                let x = SIMD4<Int16>(
                    Int16(unsafe row[i]), Int16(unsafe row[i &+ 1]), Int16(unsafe row[i &+ 2]), 0)
                let r = (x &+ paethSIMD4(a, b, c)) & 0xFF
                unsafe row[i] = UInt8(truncatingIfNeeded: r[0])
                unsafe row[i &+ 1] = UInt8(truncatingIfNeeded: r[1])
                unsafe row[i &+ 2] = UInt8(truncatingIfNeeded: r[2])
                a = r
                c = b
                i &+= 3
            }
            return
        }
        for i in bpp..<byteCount {
            let pred = paethPredictor(Int(unsafe row[i - bpp]), Int(unsafe prev[i]), Int(unsafe prev[i - bpp]))
            unsafe row[i] = unsafe row[i] &+ pred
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
                let tr = UInt32(unsafe rgba[off]) &* UInt32(a) &+ 128
                let tg = UInt32(unsafe rgba[off &+ 1]) &* UInt32(a) &+ 128
                let tb = UInt32(unsafe rgba[off &+ 2]) &* UInt32(a) &+ 128
                unsafe dst[off] = UInt8(truncatingIfNeeded: (tr &+ (tr &>> 8)) &>> 8)
                unsafe dst[off &+ 1] = UInt8(truncatingIfNeeded: (tg &+ (tg &>> 8)) &>> 8)
                unsafe dst[off &+ 2] = UInt8(truncatingIfNeeded: (tb &+ (tb &>> 8)) &>> 8)
                unsafe dst[off &+ 3] = UInt8(a)
            }
        }
    }
}
