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
    /// caller has already sanitized). Pixels outside `rect` are unchanged, and none outside `bounds`
    /// is read: around the picture there is only the empty room of its frame.
    ///
    /// Uses Apple Accelerate `vImageBoxConvolve_ARGB8888` across three box passes (G-01).
    static func blur(_ raster: inout RenderRaster, rect: PixelRect, within bounds: PixelRect? = nil, radius: Double) {
        let radii = boxRadii(sigma: radius)
        guard let target = rect.clipped(to: raster.bounds), !radii.isEmpty else { return }
        let activeRadii = radii.filter { $0 > 0 }
        guard !activeRadii.isEmpty else { return }
        let margin = activeRadii.reduce(0, +)
        let expanded = PixelRect(
            x: target.x - margin, y: target.y - margin, width: target.width + 2 * margin,
            height: target.height + 2 * margin)
        guard let region = expanded.clipped(to: bounds ?? raster.bounds)?.clipped(to: raster.bounds) else { return }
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
            let bytes = unsafe base.assumingMemoryBound(to: UInt8.self)
            var y0 = 0
            while y0 < h {
                let y1 = min(y0 + blockSize, h)
                var x0 = 0
                while x0 < w {
                    let x1 = min(x0 + blockSize, w)
                    var sum = SIMD4<Int32>.zero
                    for y in y0..<y1 {
                        var offset = y * rowBytes + x0 * 4
                        for _ in x0..<x1 {
                            sum &+= unsafe SIMD4<Int32>(
                                Int32(bytes[offset]), Int32(bytes[offset &+ 1]),
                                Int32(bytes[offset &+ 2]), Int32(bytes[offset &+ 3]))
                            offset &+= 4
                        }
                    }
                    let count = Int32((x1 - x0) * (y1 - y0))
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
        raster.replace(target, from: pixels, regionRect: target)
    }

    /// Background-matched cosmetic erase (G-02, never secure): fills `rect` by smooth inverse-distance
    /// bilinear interpolation of the sanitized pixels immediately bordering `rect`.
    static func erase(_ raster: inout RenderRaster, rect: PixelRect, within limits: PixelRect? = nil) {
        guard let bounds = (limits ?? raster.bounds).clipped(to: raster.bounds),
            let target = rect.clipped(to: bounds)
        else { return }
        let hasLeft = target.x > bounds.x
        let hasRight = target.maxX < bounds.maxX
        let hasTop = target.y > bounds.y
        let hasBottom = target.maxY < bounds.maxY
        if !(hasLeft || hasRight || hasTop || hasBottom) {
            // Full-canvas erase has no outer perimeter to sample; fill with the sanitized 4-corner average
            // so the effect is never a silent no-op while preserving RED-01 (raster is already sanitized).
            let bytes = raster.bytes
            let rw = raster.width
            let corners = [
                (bounds.x, bounds.y), (bounds.maxX - 1, bounds.y), (bounds.x, bounds.maxY - 1),
                (bounds.maxX - 1, bounds.maxY - 1),
            ]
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

        let expanded = PixelRect(
            x: hasLeft ? target.x - 1 : target.x,
            y: hasTop ? target.y - 1 : target.y,
            width: target.width + (hasLeft ? 1 : 0) + (hasRight ? 1 : 0),
            height: target.height + (hasTop ? 1 : 0) + (hasBottom ? 1 : 0))
        let ring = raster.pixels(in: expanded)
        let ringW = expanded.width
        let ox = hasLeft ? 1 : 0
        let oy = hasTop ? 1 : 0

        let w = target.width
        let h = target.height
        var out = [UInt8](repeating: 0, count: w * h * 4)

        ring.withUnsafeBufferPointer { rBuf in
            out.withUnsafeMutableBufferPointer { oBuf in
                guard let s = rBuf.baseAddress, let d = oBuf.baseAddress else { return }
                @inline(__always)
                func sample(_ rx: Int, _ ry: Int) -> SIMD4<Double> {
                    let i = (ry * ringW + rx) * 4
                    return unsafe SIMD4<Double>(Double(s[i]), Double(s[i + 1]), Double(s[i + 2]), Double(s[i + 3]))
                }
                for y in 0..<h {
                    let ry = y + oy
                    let leftColor = hasLeft ? sample(0, ry) : .zero
                    let rightColor = hasRight ? sample(ox + w, ry) : .zero
                    let dTop = Double(y + 1)
                    let dBottom = Double(h - y)
                    for x in 0..<w {
                        let rx = x + ox
                        var acc = SIMD4<Double>.zero
                        var weightSum = 0.0
                        if hasLeft {
                            let wt = 1.0 / Double(x + 1)
                            acc += leftColor * wt
                            weightSum += wt
                        }
                        if hasRight {
                            let wt = 1.0 / Double(w - x)
                            acc += rightColor * wt
                            weightSum += wt
                        }
                        if hasTop {
                            let wt = 1.0 / dTop
                            acc += sample(rx, 0) * wt
                            weightSum += wt
                        }
                        if hasBottom {
                            let wt = 1.0 / dBottom
                            acc += sample(rx, oy + h) * wt
                            weightSum += wt
                        }
                        let inv = weightSum > 0 ? 1.0 / weightSum : 0
                        let dst = (y * w + x) * 4
                        unsafe d[dst] = UInt8(min(max((acc[0] * inv).rounded(), 0), 255))
                        unsafe d[dst + 1] = UInt8(min(max((acc[1] * inv).rounded(), 0), 255))
                        unsafe d[dst + 2] = UInt8(min(max((acc[2] * inv).rounded(), 0), 255))
                        unsafe d[dst + 3] = UInt8(min(max((acc[3] * inv).rounded(), 0), 255))
                    }
                }
            }
        }
        raster.replace(target, from: out, regionRect: target)
    }
}
