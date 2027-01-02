import Accelerate.vImage
import Darwin
import Domain
import Foundation

/// Cosmetic obfuscation (FR-06: never secure). Deterministic operations on premultiplied pixels
/// keep results identical across runs, which the RED-01 byte comparisons rely on.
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

    /// Exact temporary pixel-equivalent scratch required by `blur` for budget admission
    /// (`RenderEngine.checkBudget`). Accounts for `pixels`, `scratch`, and vImage's temp buffer.
    static func blurScratchPixels(regionWidth: Int, regionHeight: Int, radii: [Int]) -> Int {
        let active = radii.filter { $0 > 0 }
        guard regionWidth > 0, regionHeight > 0, !active.isEmpty else { return 0 }
        let region = regionWidth * regionHeight
        let maxKernel = UInt32(min(2 * (active.max() ?? 0) + 1, Int(UInt32.max)))
        let tempBytes = vImageTempBufferBytes(width: regionWidth, height: regionHeight, kernel: maxKernel)
        let tempPixels = (tempBytes + 3) / 4
        return 2 * region + tempPixels
    }

    /// Exact `vImageBoxConvolve_ARGB8888` temporary buffer size in bytes for the given dimensions
    /// and odd kernel side.
    private static func vImageTempBufferBytes(width: Int, height: Int, kernel: UInt32) -> Int {
        guard width > 0, height > 0, kernel >= 1, kernel % 2 == 1 else { return 0 }
        var src = unsafe vImage_Buffer(
            data: nil, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
        var dst = unsafe src
        let result = unsafe vImageBoxConvolve_ARGB8888(
            &src, &dst, nil, 0, 0, kernel, kernel, nil,
            vImage_Flags(kvImageEdgeExtend | kvImageGetTempBufferSize))
        return result > 0 ? result : 0
    }

    /// Blurs the pixels inside `rect`, sampling neighbors from the surrounding raster (which the
    /// caller has already sanitized). Pixels outside `rect` are unchanged.
    ///
    /// Uses Apple Accelerate `vImageBoxConvolve_ARGB8888` across three box passes (G-01).
    static func blur(_ raster: inout RenderRaster, rect: PixelRect, radius: Double) {
        let radii = boxRadii(sigma: radius)
        guard let target = rect.clipped(to: raster.bounds), !radii.isEmpty else { return }
        let activeRadii = radii.filter { $0 > 0 }
        guard !activeRadii.isEmpty else { return }
        let margin = activeRadii.reduce(0, +)
        let expanded = PixelRect(
            x: target.x - margin, y: target.y - margin, width: target.width + 2 * margin,
            height: target.height + 2 * margin)
        guard let region = expanded.clipped(to: raster.bounds) else { return }
        var pixels = raster.pixels(in: region)
        var scratch = [UInt8](repeating: 0, count: pixels.count)
        let w = region.width
        let h = region.height
        let rowBytes = w * 4
        let maxKernel = UInt32(min(2 * (activeRadii.max() ?? 0) + 1, Int(UInt32.max)))
        let tempBytes = vImageTempBufferBytes(width: w, height: h, kernel: maxKernel)
        var temp = [UInt8](repeating: 0, count: max(1, tempBytes))

        var pixelsIsCurrent = true
        // Invariant: `pixels` and `scratch` each hold `w * h * 4` bytes; `temp` holds `tempBytes`
        // as queried from `kvImageGetTempBufferSize` for the largest kernel.
        let vImageSucceeded = pixels.withUnsafeMutableBytes { pixelsBuf in
            scratch.withUnsafeMutableBytes { scratchBuf in
                temp.withUnsafeMutableBytes { tempBuf in
                    guard let pBase = pixelsBuf.baseAddress, let sBase = scratchBuf.baseAddress,
                        let tBase = tempBuf.baseAddress
                    else { return false }
                    var bufA = unsafe vImage_Buffer(
                        data: pBase, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
                    var bufB = unsafe vImage_Buffer(
                        data: sBase, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
                    for r in activeRadii {
                        let k = UInt32(2 * r + 1)
                        let err: vImage_Error
                        if pixelsIsCurrent {
                            err = unsafe vImageBoxConvolve_ARGB8888(
                                &bufA, &bufB, tempBytes > 0 ? tBase : nil, 0, 0, k, k, nil,
                                vImage_Flags(kvImageEdgeExtend))
                        } else {
                            err = unsafe vImageBoxConvolve_ARGB8888(
                                &bufB, &bufA, tempBytes > 0 ? tBase : nil, 0, 0, k, k, nil,
                                vImage_Flags(kvImageEdgeExtend))
                        }
                        guard err == kvImageNoError else { return false }
                        pixelsIsCurrent.toggle()
                    }
                    return true
                }
            }
        }
        guard vImageSucceeded else { return }
        raster.replace(target, from: pixelsIsCurrent ? pixels : scratch, regionRect: region)
    }

    /// Replaces each `blockSize` square (aligned to `rect`'s origin, clipped to it) with its mean,
    /// operating directly in-place on `raster` without copying the region out and back.
    static func pixelate(_ raster: inout RenderRaster, rect: PixelRect, blockSize: Int) {
        guard let target = rect.clipped(to: raster.bounds), blockSize > 1 else { return }
        let rowBytes = raster.width * 4
        let xStart = target.x, yStart = target.y
        let xEnd = target.maxX, yEnd = target.maxY
        // Invariant: `target` is clipped to `raster.bounds`, so every byte lies inside `raster.bytes`.
        unsafe raster.withMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            let bytes = unsafe base.assumingMemoryBound(to: UInt8.self)
            var y0 = yStart
            while y0 < yEnd {
                let y1 = min(y0 + blockSize, yEnd)
                var x0 = xStart
                while x0 < xEnd {
                    let x1 = min(x0 + blockSize, xEnd)
                    var sum = SIMD4<Int64>.zero
                    for y in y0..<y1 {
                        var offset = y * rowBytes + x0 * 4
                        let rowLimit = y * rowBytes + x1 * 4
                        while offset < rowLimit {
                            sum &+= unsafe SIMD4<Int64>(
                                Int64(bytes[offset]), Int64(bytes[offset &+ 1]),
                                Int64(bytes[offset &+ 2]), Int64(bytes[offset &+ 3]))
                            offset &+= 4
                        }
                    }
                    let count = Int64((x1 - x0) * (y1 - y0))
                    let half = count / 2
                    var mean: (UInt8, UInt8, UInt8, UInt8) = (
                        UInt8(truncatingIfNeeded: (sum[0] &+ half) / count),
                        UInt8(truncatingIfNeeded: (sum[1] &+ half) / count),
                        UInt8(truncatingIfNeeded: (sum[2] &+ half) / count),
                        UInt8(truncatingIfNeeded: (sum[3] &+ half) / count)
                    )
                    let blockRowBytes = (x1 - x0) * 4
                    withUnsafePointer(to: &mean) { pat in
                        for y in y0..<y1 {
                            unsafe memset_pattern4(base.advanced(by: y * rowBytes + x0 * 4), pat, blockRowBytes)
                        }
                    }
                    x0 = x1
                }
                y0 = y1
            }
        }
    }

    /// Background-matched cosmetic erase (G-02, never secure): fills `rect` by smooth inverse-distance
    /// bilinear interpolation of the sanitized pixels immediately bordering `rect`, reading only the
    /// 4 one-pixel border strips and writing directly into `raster` with precomputed reciprocals.
    static func erase(_ raster: inout RenderRaster, rect: PixelRect) {
        guard let target = rect.clipped(to: raster.bounds) else { return }
        let rw = raster.width
        let rh = raster.height
        let hasLeft = target.x > 0
        let hasRight = target.maxX < rw
        let hasTop = target.y > 0
        let hasBottom = target.maxY < rh
        if !(hasLeft || hasRight || hasTop || hasBottom) {
            // Full-canvas erase has no outer perimeter to sample; fill with the sanitized 4-corner average
            // so the effect is never a silent no-op while preserving RED-01 (raster is already sanitized).
            let bytes = raster.bytes
            let corners = [(0, 0), (rw - 1, 0), (0, rh - 1), (rw - 1, rh - 1)]
            var r = 0, g = 0, b = 0, a = 0
            for (cx, cy) in corners {
                let i = (cy * rw + cx) * 4
                r += Int(bytes[i])
                g += Int(bytes[i + 1])
                b += Int(bytes[i + 2])
                a += Int(bytes[i + 3])
            }
            let avg = RGBA(
                r: UInt8((r + 2) / 4), g: UInt8((g + 2) / 4), b: UInt8((b + 2) / 4), a: UInt8((a + 2) / 4))
            raster.fill(target, with: avg)
            return
        }

        let w = target.width
        let h = target.height
        let rowBytes = rw * 4

        // Extract only the four 1-pixel perimeter strips (O(w + h)) before writing `target` in place.
        var topStrip = [SIMD4<Double>]()
        var bottomStrip = [SIMD4<Double>]()
        var leftStrip = [SIMD4<Double>]()
        var rightStrip = [SIMD4<Double>]()
        if hasTop { topStrip = [SIMD4<Double>](repeating: .zero, count: w) }
        if hasBottom { bottomStrip = [SIMD4<Double>](repeating: .zero, count: w) }
        if hasLeft { leftStrip = [SIMD4<Double>](repeating: .zero, count: h) }
        if hasRight { rightStrip = [SIMD4<Double>](repeating: .zero, count: h) }

        unsafe raster.bytes.withUnsafeBytes { raw in
            guard let ptr = unsafe raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            @inline(__always)
            func loadPixel(_ x: Int, _ y: Int) -> SIMD4<Double> {
                let i = y * rowBytes + x * 4
                return unsafe SIMD4<Double>(
                    Double(ptr[i]), Double(ptr[i &+ 1]), Double(ptr[i &+ 2]), Double(ptr[i &+ 3]))
            }
            if hasTop {
                let ty = target.y - 1
                for x in 0..<w { topStrip[x] = loadPixel(target.x + x, ty) }
            }
            if hasBottom {
                let by = target.maxY
                for x in 0..<w { bottomStrip[x] = loadPixel(target.x + x, by) }
            }
            if hasLeft {
                let lx = target.x - 1
                for y in 0..<h { leftStrip[y] = loadPixel(lx, target.y + y) }
            }
            if hasRight {
                let rx = target.maxX
                for y in 0..<h { rightStrip[y] = loadPixel(rx, target.y + y) }
            }
        }

        // Precompute horizontal reciprocals once per erase (eliminating 2 divisions per pixel).
        let invLeft = hasLeft ? (0..<w).map { 1.0 / Double($0 + 1) } : []
        let invRight = hasRight ? (0..<w).map { 1.0 / Double(w - $0) } : []
        let horizWeight = (0..<w).map { (hasLeft ? invLeft[$0] : 0.0) + (hasRight ? invRight[$0] : 0.0) }
        let allFourEdges = hasLeft && hasRight && hasTop && hasBottom

        unsafe raster.withMutableBytes { outBuf in
            guard let d = unsafe outBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            topStrip.withUnsafeBufferPointer { topBuf in
                bottomStrip.withUnsafeBufferPointer { botBuf in
                    invLeft.withUnsafeBufferPointer { invLBuf in
                        invRight.withUnsafeBufferPointer { invRBuf in
                            horizWeight.withUnsafeBufferPointer { hWBuf in
                                guard let hWPtr = hWBuf.baseAddress else { return }
                                if allFourEdges, let topPtr = topBuf.baseAddress, let botPtr = botBuf.baseAddress,
                                    let invLPtr = invLBuf.baseAddress, let invRPtr = invRBuf.baseAddress
                                {
                                    for y in 0..<h {
                                        let leftColor = leftStrip[y]
                                        let rightColor = rightStrip[y]
                                        let wTop = 1.0 / Double(y + 1)
                                        let wBottom = 1.0 / Double(h - y)
                                        let vertWeight = wTop + wBottom
                                        let dstRow = (target.y + y) * rowBytes + target.x * 4
                                        for x in 0..<w {
                                            let acc =
                                                leftColor * (unsafe invLPtr[x])
                                                + rightColor * (unsafe invRPtr[x])
                                                + (unsafe topPtr[x]) * wTop
                                                + (unsafe botPtr[x]) * wBottom
                                            let inv = 1.0 / ((unsafe hWPtr[x]) + vertWeight)
                                            let dst = dstRow + x &* 4
                                            unsafe d[dst] = UInt8(min(max((acc[0] * inv).rounded(), 0), 255))
                                            unsafe d[dst &+ 1] = UInt8(min(max((acc[1] * inv).rounded(), 0), 255))
                                            unsafe d[dst &+ 2] = UInt8(min(max((acc[2] * inv).rounded(), 0), 255))
                                            unsafe d[dst &+ 3] = UInt8(min(max((acc[3] * inv).rounded(), 0), 255))
                                        }
                                    }
                                    return
                                }
                                let topPtr = hasTop ? topBuf.baseAddress : nil
                                let botPtr = hasBottom ? botBuf.baseAddress : nil
                                let invLPtr = hasLeft ? invLBuf.baseAddress : nil
                                let invRPtr = hasRight ? invRBuf.baseAddress : nil
                                for y in 0..<h {
                                    let leftColor = hasLeft ? leftStrip[y] : .zero
                                    let rightColor = hasRight ? rightStrip[y] : .zero
                                    let wTop = hasTop ? 1.0 / Double(y + 1) : 0.0
                                    let wBottom = hasBottom ? 1.0 / Double(h - y) : 0.0
                                    let vertWeight = wTop + wBottom
                                    let dstRow = (target.y + y) * rowBytes + target.x * 4
                                    for x in 0..<w {
                                        var acc = SIMD4<Double>.zero
                                        if hasLeft, let p = unsafe invLPtr { acc += leftColor * (unsafe p[x]) }
                                        if hasRight, let p = unsafe invRPtr { acc += rightColor * (unsafe p[x]) }
                                        if hasTop, let p = unsafe topPtr { acc += (unsafe p[x]) * wTop }
                                        if hasBottom, let p = unsafe botPtr { acc += (unsafe p[x]) * wBottom }
                                        let weightSum = (unsafe hWPtr[x]) + vertWeight
                                        let inv = weightSum > 0 ? 1.0 / weightSum : 0
                                        let dst = dstRow + x &* 4
                                        unsafe d[dst] = UInt8(min(max((acc[0] * inv).rounded(), 0), 255))
                                        unsafe d[dst &+ 1] = UInt8(min(max((acc[1] * inv).rounded(), 0), 255))
                                        unsafe d[dst &+ 2] = UInt8(min(max((acc[2] * inv).rounded(), 0), 255))
                                        unsafe d[dst &+ 3] = UInt8(min(max((acc[3] * inv).rounded(), 0), 255))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
