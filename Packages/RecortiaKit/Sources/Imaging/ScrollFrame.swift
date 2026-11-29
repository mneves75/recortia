import CoreGraphics
import Darwin
import Foundation

/// One viewport frame prepared for matching: exact RGBA8 pixels (kept only while the frame's rows
/// may still be appended), a luma plane, and per-row column-block means for the coarse search.
package struct ScrollFrame: Sendable {
    package let width: Int
    package let height: Int
    /// sRGB, 8 bits per channel, premultiplied RGBA, rows top-down. Empty once demoted.
    package private(set) var pixels: [UInt8]
    package let luma: [Float]
    package let blockCount: Int
    /// `height` rows of `blockCount` mean-luma values.
    package let signature: [Float]
    /// `height` rows of `blockCount` blocks of mean R, G, B (three values each). Matching uses luma
    /// alone, which cannot tell two colors of equal luminance apart; this bounded signature keeps
    /// that evidence after the pixels are demoted, so stationarity can require colors to agree.
    package let colorSignature: [Float]

    /// Column-block layout shared by the luma and color signatures.
    private static func blockLayout(width: Int) -> (blockWidth: Int, blocks: Int) {
        let blockWidth = max(4, width / 32)
        return (blockWidth, max(1, width / blockWidth))
    }

    /// Bytes `init(image:transposed:)` holds at its peak for a frame of this size: the RGBA pixels,
    /// the luma plane and both signatures. The conversion's transient copy of the pixels (and,
    /// transposed, the decoded copy the transposition reads) is no larger than the pixels plus
    /// luma it precedes. `nil` when the arithmetic overflows.
    package static func plannedByteCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let (area, areaOverflow) = width.multipliedReportingOverflow(by: height)
        let (cells, cellsOverflow) = height.multipliedReportingOverflow(by: blockLayout(width: width).blocks)
        guard !areaOverflow, !cellsOverflow else { return nil }
        let float = MemoryLayout<Float>.stride
        // Per pixel: 4 RGBA bytes plus one Float of luma. Per cell: one luma and three color means.
        let (pixelBytes, pixelOverflow) = area.multipliedReportingOverflow(by: 4 + float)
        let (cellBytes, cellOverflow) = cells.multipliedReportingOverflow(by: 4 * float)
        guard !pixelOverflow, !cellOverflow else { return nil }
        let (total, totalOverflow) = pixelBytes.addingReportingOverflow(cellBytes)
        return totalOverflow ? nil : total
    }

    /// `transposed` swaps the frame's axes (row y becomes column y), so a page that scrolls to the
    /// right is matched and stitched as one that scrolls down; `width` and `height` are then the
    /// image's height and width.
    package init?(image: CGImage, transposed: Bool = false) {
        let width = transposed ? image.height : image.width
        let height = transposed ? image.width : image.height
        guard width > 0, height > 0,
            let pixels = transposed ? Self.transposedRGBA(image) : Self.rgba(image)
        else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels

        let pixelCount = width * height
        let luma = unsafe [Float](unsafeUninitializedCapacity: pixelCount) { dst, initializedCount in
            pixels.withUnsafeBufferPointer { src in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                let wR = SIMD4<Float>(repeating: 0.299)
                let wG = SIMD4<Float>(repeating: 0.587)
                let wB = SIMD4<Float>(repeating: 0.114)
                var i = 0
                while i + 4 <= pixelCount {
                    let p = i * 4
                    let r = SIMD4<Float>(
                        Float(unsafe s[p]), Float(unsafe s[p + 4]), Float(unsafe s[p + 8]), Float(unsafe s[p + 12]))
                    let g = SIMD4<Float>(
                        Float(unsafe s[p + 1]), Float(unsafe s[p + 5]), Float(unsafe s[p + 9]), Float(unsafe s[p + 13]))
                    let b = SIMD4<Float>(
                        Float(unsafe s[p + 2]), Float(unsafe s[p + 6]), Float(unsafe s[p + 10]), Float(unsafe s[p + 14])
                    )
                    let y = (wR * r + wG * g) + wB * b
                    unsafe d[i] = y[0]
                    unsafe d[i + 1] = y[1]
                    unsafe d[i + 2] = y[2]
                    unsafe d[i + 3] = y[3]
                    i += 4
                }
                while i < pixelCount {
                    let p = i * 4
                    let r = Float(unsafe s[p])
                    let g = Float(unsafe s[p + 1])
                    let b = Float(unsafe s[p + 2])
                    unsafe d[i] = 0.299 * r + 0.587 * g + 0.114 * b
                    i += 1
                }
            }
            initializedCount = pixelCount
        }
        self.luma = luma

        let (blockWidth, blocks) = Self.blockLayout(width: width)
        var signature = [Float](repeating: 0, count: height * blocks)
        var color = [Float](repeating: 0, count: height * blocks * 3)
        // Each block covers a contiguous x-span, avoiding per-pixel division while keeping exact
        // left-to-right Float accumulation and division order.
        pixels.withUnsafeBufferPointer { pixBuf in
            luma.withUnsafeBufferPointer { lumaBuf in
                signature.withUnsafeMutableBufferPointer { sigBuf in
                    color.withUnsafeMutableBufferPointer { colBuf in
                        guard let pixPtr = pixBuf.baseAddress, let lumaPtr = lumaBuf.baseAddress,
                            let sigPtr = sigBuf.baseAddress, let colPtr = colBuf.baseAddress
                        else { return }
                        for y in 0..<height {
                            let rowStart = y * width
                            let sigRow = y * blocks
                            for b in 0..<blocks {
                                let xStart = b * blockWidth
                                let xEnd = b + 1 < blocks ? xStart + blockWidth : width
                                let count = Float(xEnd - xStart)
                                var sigSum: Float = 0
                                var rSum: Float = 0
                                var gSum: Float = 0
                                var bSum: Float = 0
                                for x in xStart..<xEnd {
                                    let idx = rowStart + x
                                    sigSum += unsafe lumaPtr[idx]
                                    let p = idx * 4
                                    rSum += Float(unsafe pixPtr[p])
                                    gSum += Float(unsafe pixPtr[p + 1])
                                    bSum += Float(unsafe pixPtr[p + 2])
                                }
                                let cell = sigRow + b
                                unsafe sigPtr[cell] = sigSum / count
                                let cIdx = cell * 3
                                unsafe colPtr[cIdx] = rSum / count
                                unsafe colPtr[cIdx + 1] = gSum / count
                                unsafe colPtr[cIdx + 2] = bSum / count
                            }
                        }
                    }
                }
            }
        }
        self.blockCount = blocks
        self.signature = signature
        self.colorSignature = color
    }

    /// Share of (row, block) cells whose mean color differs from `other`'s by at least `tolerance`
    /// in any channel. Luma-blind comparison cannot see this: two colors of equal luminance match.
    package func colorChangedFraction(comparedTo other: ScrollFrame, tolerance: Float) -> Double {
        guard width == other.width, height == other.height, colorSignature.count == other.colorSignature.count,
            !colorSignature.isEmpty
        else { return 1 }
        var changed = 0
        let cells = colorSignature.count / 3
        for cell in 0..<cells {
            let i = cell * 3
            if abs(colorSignature[i] - other.colorSignature[i]) >= tolerance
                || abs(colorSignature[i + 1] - other.colorSignature[i + 1]) >= tolerance
                || abs(colorSignature[i + 2] - other.colorSignature[i + 2]) >= tolerance
            {
                changed += 1
            }
        }
        return Double(changed) / Double(cells)
    }

    /// The matching data only; the pixels have either been appended or are no longer needed.
    package func demoted() -> ScrollFrame {
        var copy = self
        copy.pixels = []
        return copy
    }

    package var byteCount: Int {
        pixels.count + (luma.count + signature.count + colorSignature.count) * MemoryLayout<Float>.stride
    }

    package func pixelRows(_ rows: Range<Int>) -> ArraySlice<UInt8> {
        pixels[(rows.lowerBound * width * 4)..<(rows.upperBound * width * 4)]
    }

    package func lumaRows(_ rows: Range<Int>) -> ArraySlice<Float> {
        luma[(rows.lowerBound * width)..<(rows.upperBound * width)]
    }

    package func signatureRows(_ rows: Range<Int>) -> ArraySlice<Float> {
        signature[(rows.lowerBound * blockCount)..<(rows.upperBound * blockCount)]
    }

    /// Copies `height` rows of `width` RGBA8 pixels from `source` into `destination` with the axes
    /// swapped: source pixel (x, y) lands at row x, column `columnOffset + y` of a destination
    /// `destinationWidth` pixels wide. Pixels are moved whole, never blended.
    package static func transpose(
        _ source: ArraySlice<UInt8>, width: Int, height: Int, into destination: inout [UInt8],
        destinationWidth: Int, columnOffset: Int = 0
    ) {
        guard width > 0, height > 0 else { return }
        precondition(source.count >= width * height * 4)
        precondition(destination.count >= ((width - 1) * destinationWidth + columnOffset + height) * 4)
        source.withUnsafeBytes { srcBuf in
            destination.withUnsafeMutableBytes { dstBuf in
                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                unsafe transposeRaw(
                    srcBase, width: width, height: height, into: dstBase, destinationWidth: destinationWidth,
                    columnOffset: columnOffset)
            }
        }
    }

    /// 32×32 cache-tiled raw RGBA32 transpose; callers validate buffer bounds before invoking.
    static func transposeRaw(
        _ srcBase: UnsafeRawPointer, width: Int, height: Int, into dstBase: UnsafeMutableRawPointer,
        destinationWidth: Int, columnOffset: Int = 0
    ) {
        let dstAligned = Int(bitPattern: dstBase) & 3 == 0
        let tile = 32
        var ty = 0
        while ty < height {
            let yEnd = min(ty + tile, height)
            var tx = 0
            while tx < width {
                let xEnd = min(tx + tile, width)
                for y in ty..<yEnd {
                    let srcRow = y * width
                    let dstCol = columnOffset + y
                    for x in tx..<xEnd {
                        let srcOffset = (srcRow + x) * 4
                        let dstOffset = (x * destinationWidth + dstCol) * 4
                        if dstAligned {
                            let pixel = unsafe srcBase.loadUnaligned(fromByteOffset: srcOffset, as: UInt32.self)
                            unsafe dstBase.storeBytes(of: pixel, toByteOffset: dstOffset, as: UInt32.self)
                        } else {
                            unsafe dstBase.advanced(by: dstOffset).copyMemory(
                                from: srcBase.advanced(by: srcOffset), byteCount: 4)
                        }
                    }
                }
                tx += tile
            }
            ty += tile
        }
    }

    /// The canonical pixels with the axes swapped. The decoded copy is released when this returns,
    /// before the luma plane is allocated.
    private static func transposedRGBA(_ image: CGImage) -> [UInt8]? {
        guard let source = rgba(image) else { return nil }
        return unsafe [UInt8](unsafeUninitializedCapacity: source.count) { dst, initializedCount in
            source.withUnsafeBytes { src in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                unsafe transposeRaw(
                    s, width: image.width, height: image.height, into: d, destinationWidth: image.height)
            }
            initializedCount = source.count
        }
    }

    /// Reads canonical sRGB RGBA8 bytes directly when possible; otherwise draws into a canonical
    /// bitmap context backed directly by the returned array.
    private static func rgba(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        let dstRowBytes = width * 4
        let totalBytes = dstRowBytes * height
        if RenderRaster.isCanonicalSRGB(image), image.bytesPerRow >= dstRowBytes,
            let cfData = image.dataProvider?.data,
            CFDataGetLength(cfData) >= (height - 1) * image.bytesPerRow + dstRowBytes,
            let srcPtr = unsafe CFDataGetBytePtr(cfData)
        {
            let srcRowBytes = image.bytesPerRow
            let forceOpaque = image.alphaInfo == .noneSkipLast
            return withExtendedLifetime(cfData) {
                unsafe [UInt8](unsafeUninitializedCapacity: totalBytes) { dst, initializedCount in
                    guard let dstBase = dst.baseAddress else { return }
                    if srcRowBytes == dstRowBytes {
                        _ = unsafe memcpy(dstBase, srcPtr, totalBytes)
                    } else {
                        for y in 0..<height {
                            _ = unsafe memcpy(
                                dstBase.advanced(by: y * dstRowBytes), srcPtr.advanced(by: y * srcRowBytes),
                                dstRowBytes)
                        }
                    }
                    if forceOpaque {
                        let raw = unsafe UnsafeMutableRawBufferPointer(start: dstBase, count: totalBytes)
                        let mask: UInt64 = 0xFF00_0000_FF00_0000
                        var i = 0
                        while i + 8 <= totalBytes {
                            let w = UInt64(
                                littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                            unsafe raw.storeBytes(of: (w | mask).littleEndian, toByteOffset: i, as: UInt64.self)
                            i += 8
                        }
                        if i + 3 < totalBytes { unsafe raw[i + 3] = 255 }
                    }
                    initializedCount = totalBytes
                }
            }
        }
        guard let space = RenderRaster.colorSpace else { return nil }
        var ok = false
        let pixels = unsafe [UInt8](unsafeUninitializedCapacity: totalBytes) { dst, initializedCount in
            guard let base = dst.baseAddress,
                let context = unsafe CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: dstRowBytes,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else {
                initializedCount = 0
                return
            }
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            ok = true
            initializedCount = totalBytes
        }
        return ok ? pixels : nil
    }
}
