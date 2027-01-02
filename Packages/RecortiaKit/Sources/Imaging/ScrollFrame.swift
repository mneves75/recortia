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
        let (blockWidth, blocks) = Self.blockLayout(width: width)
        var luma = [Float]()
        var signature = [Float]()
        var color = [Float]()
        // Single pass over `pixels`: computes `luma`, row-block `signature`, and `colorSignature`
        // while keeping exact left-to-right Float accumulation order for luma block sums.
        luma = unsafe [Float](unsafeUninitializedCapacity: pixelCount) { lumaDst, lumaInitCount in
            signature = unsafe [Float](unsafeUninitializedCapacity: height * blocks) { sigDst, sigInitCount in
                color = unsafe [Float](unsafeUninitializedCapacity: height * blocks * 3) { colDst, colInitCount in
                    pixels.withUnsafeBytes { pixRaw in
                        guard let pixBase = pixRaw.baseAddress,
                            let lumaPtr = lumaDst.baseAddress,
                            let sigPtr = sigDst.baseAddress,
                            let colPtr = colDst.baseAddress
                        else { return }
                        let wR = SIMD4<Float>(repeating: 0.299)
                        let wG = SIMD4<Float>(repeating: 0.587)
                        let wB = SIMD4<Float>(repeating: 0.114)
                        let mask8 = SIMD4<UInt32>(repeating: 0xFF)
                        for y in 0..<height {
                            let rowStart = y * width
                            let sigRow = y * blocks
                            for b in 0..<blocks {
                                let xStart = b * blockWidth
                                let xEnd = b + 1 < blocks ? xStart + blockWidth : width
                                let count = Float(xEnd - xStart)
                                var sigSum: Float = 0
                                var rAcc = SIMD4<UInt32>.zero
                                var gAcc = SIMD4<UInt32>.zero
                                var bAcc = SIMD4<UInt32>.zero
                                var x = xStart
                                while x + 4 <= xEnd {
                                    let idx = rowStart + x
                                    let q = unsafe pixRaw.loadUnaligned(
                                        fromByteOffset: idx &* 4, as: SIMD4<UInt32>.self)
                                    let rU = q & mask8
                                    let gU = (q &>> 8) & mask8
                                    let bU = (q &>> 16) & mask8
                                    rAcc &+= rU
                                    gAcc &+= gU
                                    bAcc &+= bU
                                    let ly = (wR * SIMD4<Float>(rU) + wG * SIMD4<Float>(gU)) + wB * SIMD4<Float>(bU)
                                    withUnsafeBytes(of: ly) { raw in
                                        if let b = raw.baseAddress {
                                            _ = unsafe memcpy(lumaPtr.advanced(by: idx), b, 16)
                                        }
                                    }
                                    sigSum = (((sigSum + ly[0]) + ly[1]) + ly[2]) + ly[3]
                                    x &+= 4
                                }
                                var rTail: UInt32 = 0
                                var gTail: UInt32 = 0
                                var bTail: UInt32 = 0
                                while x < xEnd {
                                    let idx = rowStart + x
                                    let p = idx &* 4
                                    let rv = UInt32(unsafe pixBase.load(fromByteOffset: p, as: UInt8.self))
                                    let gv = UInt32(unsafe pixBase.load(fromByteOffset: p &+ 1, as: UInt8.self))
                                    let bv = UInt32(unsafe pixBase.load(fromByteOffset: p &+ 2, as: UInt8.self))
                                    let ly = 0.299 * Float(rv) + 0.587 * Float(gv) + 0.114 * Float(bv)
                                    unsafe lumaPtr[idx] = ly
                                    sigSum += ly
                                    rTail &+= rv
                                    gTail &+= gv
                                    bTail &+= bv
                                    x &+= 1
                                }
                                let rSum = Float(rAcc[0] &+ rAcc[1] &+ rAcc[2] &+ rAcc[3] &+ rTail)
                                let gSum = Float(gAcc[0] &+ gAcc[1] &+ gAcc[2] &+ gAcc[3] &+ gTail)
                                let bSum = Float(bAcc[0] &+ bAcc[1] &+ bAcc[2] &+ bAcc[3] &+ bTail)
                                let cell = sigRow &+ b
                                unsafe sigPtr[cell] = sigSum / count
                                let cIdx = cell &* 3
                                unsafe colPtr[cIdx] = rSum / count
                                unsafe colPtr[cIdx &+ 1] = gSum / count
                                unsafe colPtr[cIdx &+ 2] = bSum / count
                            }
                        }
                    }
                    colInitCount = height * blocks * 3
                }
                sigInitCount = height * blocks
            }
            lumaInitCount = pixelCount
        }
        self.luma = luma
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

    /// 32×32 cache-tiled raw RGBA32 transpose with 4×4 SIMD register blocks; callers validate buffer
    /// bounds before invoking.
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
                var y = ty
                while y + 4 <= yEnd {
                    let dstCol = columnOffset + y
                    let srcRow0 = y * width
                    let srcRow1 = srcRow0 + width
                    let srcRow2 = srcRow1 + width
                    let srcRow3 = srcRow2 + width
                    var x = tx
                    while x + 4 <= xEnd {
                        let r0 = unsafe srcBase.loadUnaligned(fromByteOffset: (srcRow0 + x) * 4, as: SIMD4<UInt32>.self)
                        let r1 = unsafe srcBase.loadUnaligned(fromByteOffset: (srcRow1 + x) * 4, as: SIMD4<UInt32>.self)
                        let r2 = unsafe srcBase.loadUnaligned(fromByteOffset: (srcRow2 + x) * 4, as: SIMD4<UInt32>.self)
                        let r3 = unsafe srcBase.loadUnaligned(fromByteOffset: (srcRow3 + x) * 4, as: SIMD4<UInt32>.self)
                        let c0 = SIMD4<UInt32>(r0[0], r1[0], r2[0], r3[0])
                        let c1 = SIMD4<UInt32>(r0[1], r1[1], r2[1], r3[1])
                        let c2 = SIMD4<UInt32>(r0[2], r1[2], r2[2], r3[2])
                        let c3 = SIMD4<UInt32>(r0[3], r1[3], r2[3], r3[3])
                        let dstOff0 = (x * destinationWidth + dstCol) * 4
                        let dstStep = destinationWidth * 4
                        withUnsafeBytes(of: c0) {
                            unsafe dstBase.advanced(by: dstOff0).copyMemory(from: $0.baseAddress!, byteCount: 16)
                        }
                        withUnsafeBytes(of: c1) {
                            unsafe dstBase.advanced(by: dstOff0 + dstStep).copyMemory(
                                from: $0.baseAddress!, byteCount: 16)
                        }
                        withUnsafeBytes(of: c2) {
                            unsafe dstBase.advanced(by: dstOff0 + dstStep * 2).copyMemory(
                                from: $0.baseAddress!, byteCount: 16)
                        }
                        withUnsafeBytes(of: c3) {
                            unsafe dstBase.advanced(by: dstOff0 + dstStep * 3).copyMemory(
                                from: $0.baseAddress!, byteCount: 16)
                        }
                        x += 4
                    }
                    while x < xEnd {
                        for dy in 0..<4 {
                            let srcOffset = ((y + dy) * width + x) * 4
                            let dstOffset = (x * destinationWidth + dstCol + dy) * 4
                            if dstAligned {
                                let pixel = unsafe srcBase.loadUnaligned(fromByteOffset: srcOffset, as: UInt32.self)
                                unsafe dstBase.storeBytes(of: pixel, toByteOffset: dstOffset, as: UInt32.self)
                            } else {
                                unsafe dstBase.advanced(by: dstOffset).copyMemory(
                                    from: srcBase.advanced(by: srcOffset), byteCount: 4)
                            }
                        }
                        x += 1
                    }
                    y += 4
                }
                while y < yEnd {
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
                    y += 1
                }
                tx += tile
            }
            ty += tile
        }
    }

    /// The canonical pixels with the axes swapped. Transposes directly from canonical sRGB backing
    /// bytes when available, avoiding a redundant full-frame intermediate copy.
    private static func transposedRGBA(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        if let direct = unsafe RenderRaster.withCanonicalBytes(
            in: image,
            { srcPtr, _, totalBytes, forceOpaque -> [UInt8] in
                unsafe [UInt8](unsafeUninitializedCapacity: totalBytes) { dst, initializedCount in
                    guard let d = dst.baseAddress else { return }
                    unsafe transposeRaw(
                        srcPtr, width: width, height: height, into: d, destinationWidth: height)
                    if forceOpaque {
                        let raw = unsafe UnsafeMutableRawBufferPointer(start: d, count: totalBytes)
                        let mask: UInt64 = 0xFF00_0000_FF00_0000
                        var i = 0
                        while i + 8 <= totalBytes {
                            let w = UInt64(
                                littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                            unsafe raw.storeBytes(of: (w | mask).littleEndian, toByteOffset: i, as: UInt64.self)
                            i &+= 8
                        }
                        if i + 3 < totalBytes { unsafe raw[i + 3] = 255 }
                    }
                    initializedCount = totalBytes
                }
            })
        {
            return direct
        }
        guard let source = rgba(image) else { return nil }
        return unsafe [UInt8](unsafeUninitializedCapacity: source.count) { dst, initializedCount in
            source.withUnsafeBytes { src in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                unsafe transposeRaw(
                    s, width: width, height: height, into: d, destinationWidth: height)
            }
            initializedCount = source.count
        }
    }

    /// Reads canonical sRGB RGBA8 bytes directly when tightly packed and standalone; otherwise
    /// draws into a zero-initialized canonical bitmap context backed by the returned array.
    private static func rgba(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        guard let totalBytes = RenderRaster.byteCount(width: width, height: height) else { return nil }
        let dstRowBytes = width * 4
        // Requiring `bytesPerRow == dstRowBytes` and exact `CFDataGetLength == totalBytes` proves
        // `image` is not a parent-backed `CGImage.cropping(to:)` subimage whose data provider
        // starts at the parent's (0, 0) instead of the crop origin.
        if RenderRaster.isCanonicalSRGB(image), image.bytesPerRow == dstRowBytes,
            let cfData = image.dataProvider?.data,
            CFDataGetLength(cfData) == totalBytes,
            let srcPtr = unsafe CFDataGetBytePtr(cfData)
        {
            let forceOpaque = image.alphaInfo == .noneSkipLast
            return withExtendedLifetime(cfData) {
                unsafe [UInt8](unsafeUninitializedCapacity: totalBytes) { dst, initializedCount in
                    guard let dstBase = dst.baseAddress else { return }
                    _ = unsafe memcpy(dstBase, srcPtr, totalBytes)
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
        var pixels = [UInt8](repeating: 0, count: totalBytes)
        pixels.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress,
                let context = unsafe CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: dstRowBytes,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            ok = true
        }
        return ok ? pixels : nil
    }
}
