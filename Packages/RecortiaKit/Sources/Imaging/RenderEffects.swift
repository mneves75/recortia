import Darwin
import Domain
import Foundation

/// Cosmetic obfuscation (FR-06: never secure). Integer arithmetic on premultiplied pixels keeps
/// results identical across runs and machines, which the RED-01 byte comparisons rely on.
enum RenderEffects {
    /// Box radii for three passes approximating a Gaussian with standard deviation `sigma`.
    static func boxRadii(sigma: Double) -> [Int] {
        guard sigma.isFinite, sigma >= 0.5 else { return [] }
        let passes = 3.0
        let ideal = (12 * sigma * sigma / passes + 1).squareRoot()
        var lower = Int(ideal.rounded(.down))
        if lower % 2 == 0 { lower -= 1 }
        lower = max(1, lower)
        let upper = lower + 2
        let lowerDouble = Double(lower)
        let split =
            (12 * sigma * sigma - passes * lowerDouble * lowerDouble - 4 * passes * lowerDouble - 3 * passes)
            / (-4 * lowerDouble - 4)
        let lowerCount = Int(split.rounded())
        // Widths are odd, so width / 2 is the box radius.
        return (0..<3).map { ($0 < lowerCount ? lower : upper) / 2 }
    }

    /// Blurs the pixels inside `rect`, sampling neighbors from the surrounding raster (which the
    /// caller has already sanitized). Pixels outside `rect` are unchanged.
    static func blur(_ raster: inout RenderRaster, rect: PixelRect, radius: Double) {
        let radii = boxRadii(sigma: radius)
        guard let target = rect.clipped(to: raster.bounds), !radii.isEmpty else { return }
        let margin = radii.reduce(0, +)
        let expanded = PixelRect(
            x: target.x - margin, y: target.y - margin, width: target.width + 2 * margin,
            height: target.height + 2 * margin)
        guard let region = expanded.clipped(to: raster.bounds) else { return }
        var pixels = raster.pixels(in: region)
        let activeRadii = radii.filter { $0 > 0 }
        guard !activeRadii.isEmpty else { return }
        var scratch = [UInt8](repeating: 0, count: pixels.count)
        var colSums = [SIMD4<Int32>](repeating: .zero, count: region.width)
        for r in activeRadii {
            boxPassHorizontal(src: pixels, dst: &scratch, width: region.width, height: region.height, radius: r)
            boxPassVertical(
                src: scratch, dst: &pixels, colSums: &colSums, width: region.width, height: region.height, radius: r)
        }
        raster.replace(target, from: pixels, regionRect: region)
    }

    @inline(__always)
    private static func loadPixel(_ ptr: UnsafePointer<UInt8>, at pixelIndex: Int) -> SIMD4<Int32> {
        let base = pixelIndex &* 4
        return unsafe SIMD4<Int32>(
            Int32(ptr[base]), Int32(ptr[base &+ 1]), Int32(ptr[base &+ 2]), Int32(ptr[base &+ 3]))
    }

    /// Exact integer `(sum + window / 2) / window` using a 32-bit reciprocal when `window < 4096`
    /// (since `sum + half < 256 * window` and `256 * window^2 < 2^32`, the multiply-shift is exact
    /// for every pixel value), falling back to integer division for larger windows.
    @inline(__always)
    private static func storeRounded(
        _ sum: SIMD4<Int32>, half: Int32, window: Int32, recip: UInt64, to dst: UnsafeMutablePointer<UInt8>,
        at pixelIndex: Int
    ) {
        let base = pixelIndex &* 4
        let biased = sum &+ half
        if recip != 0 {
            unsafe dst[base] = UInt8(truncatingIfNeeded: (UInt64(UInt32(bitPattern: biased[0])) &* recip) >> 32)
            unsafe dst[base &+ 1] = UInt8(truncatingIfNeeded: (UInt64(UInt32(bitPattern: biased[1])) &* recip) >> 32)
            unsafe dst[base &+ 2] = UInt8(truncatingIfNeeded: (UInt64(UInt32(bitPattern: biased[2])) &* recip) >> 32)
            unsafe dst[base &+ 3] = UInt8(truncatingIfNeeded: (UInt64(UInt32(bitPattern: biased[3])) &* recip) >> 32)
        } else {
            unsafe dst[base] = UInt8(truncatingIfNeeded: biased[0] / window)
            unsafe dst[base &+ 1] = UInt8(truncatingIfNeeded: biased[1] / window)
            unsafe dst[base &+ 2] = UInt8(truncatingIfNeeded: biased[2] / window)
            unsafe dst[base &+ 3] = UInt8(truncatingIfNeeded: biased[3] / window)
        }
    }

    /// Horizontal running-sum box filter pass with edge clamping, vectorized across RGBA channels.
    private static func boxPassHorizontal(src: [UInt8], dst: inout [UInt8], width: Int, height: Int, radius: Int) {
        let window = 2 * radius + 1
        let window32 = Int32(window)
        let half32 = Int32(window / 2)
        let recip: UInt64 = window < 4096 ? ((UInt64(1) << 32) + UInt64(window) - 1) / UInt64(window) : 0
        // Invariant: `src` and `dst` each hold `width * height * 4` bytes; every index stays in bounds.
        src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                guard let s = srcBuf.baseAddress, let d = dstBuf.baseAddress else { return }
                let lastX = width - 1
                if width > window {
                    let leftEnd = radius
                    let rightStart = width - radius - 1
                    for y in 0..<height {
                        let rowBase = y * width
                        let firstPixel = unsafe loadPixel(s, at: rowBase)
                        let lastPixel = unsafe loadPixel(s, at: rowBase + lastX)
                        var sum = firstPixel &* Int32(radius + 1)
                        for k in 1...radius {
                            sum &+= unsafe loadPixel(s, at: rowBase + k)
                        }
                        for x in 0..<leftEnd {
                            unsafe storeRounded(
                                sum, half: half32, window: window32, recip: recip, to: d, at: rowBase + x)
                            let entering = unsafe loadPixel(s, at: rowBase + x + radius + 1)
                            sum &+= entering &- firstPixel
                        }
                        for x in leftEnd..<rightStart {
                            unsafe storeRounded(
                                sum, half: half32, window: window32, recip: recip, to: d, at: rowBase + x)
                            let entering = unsafe loadPixel(s, at: rowBase + x + radius + 1)
                            let leaving = unsafe loadPixel(s, at: rowBase + x - radius)
                            sum &+= entering &- leaving
                        }
                        for x in rightStart..<width {
                            unsafe storeRounded(
                                sum, half: half32, window: window32, recip: recip, to: d, at: rowBase + x)
                            let leaving = max(x - radius, 0)
                            let entering = min(x + radius + 1, lastX)
                            let enterPixel = entering == lastX ? lastPixel : unsafe loadPixel(s, at: rowBase + entering)
                            let leavePixel = unsafe loadPixel(s, at: rowBase + leaving)
                            sum &+= enterPixel &- leavePixel
                        }
                    }
                } else {
                    for y in 0..<height {
                        let rowBase = y * width
                        var sum = SIMD4<Int32>.zero
                        for k in -radius...radius {
                            sum &+= unsafe loadPixel(s, at: rowBase + min(max(k, 0), lastX))
                        }
                        for x in 0..<width {
                            unsafe storeRounded(
                                sum, half: half32, window: window32, recip: recip, to: d, at: rowBase + x)
                            let leaving = min(max(x - radius, 0), lastX)
                            let entering = min(max(x + radius + 1, 0), lastX)
                            let enterPixel = unsafe loadPixel(s, at: rowBase + entering)
                            let leavePixel = unsafe loadPixel(s, at: rowBase + leaving)
                            sum &+= enterPixel &- leavePixel
                        }
                    }
                }
            }
        }
    }

    /// Vertical running-sum box filter pass executed in row-major order over an L1-resident column
    /// sum buffer, avoiding strided column reads while preserving exact integer rounding order.
    private static func boxPassVertical(
        src: [UInt8], dst: inout [UInt8], colSums: inout [SIMD4<Int32>], width: Int, height: Int, radius: Int
    ) {
        let window = 2 * radius + 1
        let window32 = Int32(window)
        let half32 = Int32(window / 2)
        let recip: UInt64 = window < 4096 ? ((UInt64(1) << 32) + UInt64(window) - 1) / UInt64(window) : 0
        let lastY = height - 1
        // Invariant: `src` and `dst` hold `width * height * 4` bytes and `colSums` holds `width` lanes.
        src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                colSums.withUnsafeMutableBufferPointer { sumsBuf in
                    guard let s = srcBuf.baseAddress, let d = dstBuf.baseAddress, let sums = sumsBuf.baseAddress
                    else { return }
                    let topWeight = Int32(radius + 1)
                    for x in 0..<width {
                        let px = unsafe loadPixel(s, at: x)
                        unsafe sums[x] = px &* topWeight
                    }
                    let directEnd = min(radius, lastY)
                    if directEnd >= 1 {
                        for k in 1...directEnd {
                            let rowBase = k * width
                            for x in 0..<width {
                                let px = unsafe loadPixel(s, at: rowBase + x)
                                unsafe sums[x] &+= px
                            }
                        }
                    }
                    let extraBottom = radius - directEnd
                    if extraBottom > 0 {
                        let bottomBase = lastY * width
                        let bottomWeight = Int32(extraBottom)
                        for x in 0..<width {
                            let px = unsafe loadPixel(s, at: bottomBase + x)
                            unsafe sums[x] &+= px &* bottomWeight
                        }
                    }
                    for y in 0..<height {
                        let dstBase = y * width
                        if y == lastY {
                            for x in 0..<width {
                                let current = unsafe sums[x]
                                unsafe storeRounded(
                                    current, half: half32, window: window32, recip: recip, to: d, at: dstBase + x)
                            }
                        } else {
                            let leavingBase = max(y - radius, 0) * width
                            let enteringBase = min(y + radius + 1, lastY) * width
                            for x in 0..<width {
                                let current = unsafe sums[x]
                                unsafe storeRounded(
                                    current, half: half32, window: window32, recip: recip, to: d, at: dstBase + x)
                                let entering = unsafe loadPixel(s, at: enteringBase + x)
                                let leaving = unsafe loadPixel(s, at: leavingBase + x)
                                unsafe sums[x] = current &+ entering &- leaving
                            }
                        }
                    }
                }
            }
        }
    }

    /// Replaces each `blockSize` square (aligned to `rect`'s origin, clipped to it) with its mean.
    static func pixelate(_ raster: inout RenderRaster, rect: PixelRect, blockSize: Int) {
        guard let target = rect.clipped(to: raster.bounds), blockSize > 1 else { return }
        var pixels = raster.pixels(in: target)
        let w = target.width
        let h = target.height
        let rowBytes = w * 4
        // Invariant: `pixels` holds `w * h * 4` bytes; every block lies inside `0..<w, 0..<h`.
        pixels.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            let bytePtr = unsafe base.assumingMemoryBound(to: UInt8.self)
            for by in stride(from: 0, to: h, by: blockSize) {
                let y1 = min(by + blockSize, h)
                for bx in stride(from: 0, to: w, by: blockSize) {
                    let x1 = min(bx + blockSize, w)
                    let blockWidth = x1 - bx
                    let count = Int64(blockWidth * (y1 - by))
                    var sum = SIMD4<Int64>.zero
                    for y in by..<y1 {
                        let rowStart = y * w
                        var rowSum = SIMD4<Int32>.zero
                        for x in bx..<x1 {
                            rowSum &+= unsafe loadPixel(bytePtr, at: rowStart + x)
                        }
                        sum &+= SIMD4<Int64>(truncatingIfNeeded: rowSum)
                    }
                    let half = count / 2
                    var pattern: (UInt8, UInt8, UInt8, UInt8) = (
                        UInt8(truncatingIfNeeded: (sum[0] + half) / count),
                        UInt8(truncatingIfNeeded: (sum[1] + half) / count),
                        UInt8(truncatingIfNeeded: (sum[2] + half) / count),
                        UInt8(truncatingIfNeeded: (sum[3] + half) / count)
                    )
                    let fillBytes = blockWidth * 4
                    withUnsafePointer(to: &pattern) { pat in
                        for y in by..<y1 {
                            unsafe memset_pattern4(base.advanced(by: y * rowBytes + bx * 4), pat, fillBytes)
                        }
                    }
                }
            }
        }
        raster.replace(target, from: pixels, regionRect: target)
    }
}
