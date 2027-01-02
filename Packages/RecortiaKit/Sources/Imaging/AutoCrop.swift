import CoreGraphics
import Domain
import Foundation

/// Automatically trims uniform solid margins around a sanitized image (G-03).
/// Operates strictly on the sanitized base raster, never on raw source assets (RED-01/02).
public enum AutoCrop {
    public static let defaultTolerance = 6
    public static let minimumSide = 16

    /// Returns a smaller `PixelRect` with uniform outer margins removed, or `nil` if no uniform
    /// margin exists or trimming would shrink either dimension below `minimumSide`.
    public static func trimmedRect(
        of image: CGImage, tolerance: Int = defaultTolerance, minimumSide: Int = minimumSide
    ) -> PixelRect? {
        let w = image.width, h = image.height
        guard w >= minimumSide, h >= minimumSide, tolerance >= 0, tolerance <= 255 else { return nil }
        if let direct = unsafe RenderRaster.withCanonicalBytes(
            in: image,
            { ptr, rowBytes, _, opaque in
                unsafe scanTrimmedRect(
                    ptr: ptr, width: w, height: h, rowBytes: rowBytes, opaqueAlpha: opaque,
                    tolerance: tolerance, minimumSide: minimumSide)
            })
        {
            return direct
        }
        guard let raster = try? RenderRaster(image: image) else { return nil }
        return unsafe raster.bytes.withUnsafeBytes { raw -> PixelRect? in
            guard let base = raw.baseAddress else { return nil }
            return unsafe scanTrimmedRect(
                ptr: base.assumingMemoryBound(to: UInt8.self), width: w, height: h, rowBytes: w * 4,
                opaqueAlpha: false, tolerance: tolerance, minimumSide: minimumSide)
        }
    }

    private static func scanTrimmedRect(
        ptr: UnsafePointer<UInt8>, width w: Int, height h: Int, rowBytes: Int, opaqueAlpha: Bool,
        tolerance tol: Int, minimumSide: Int
    ) -> PixelRect? {
        @inline(__always)
        func px(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let i = y * rowBytes + x * 4
            return unsafe (
                Int(ptr[i]), Int(ptr[i &+ 1]), Int(ptr[i &+ 2]), opaqueAlpha ? 255 : Int(ptr[i &+ 3])
            )
        }
        @inline(__always)
        func matches(_ c: (r: Int, g: Int, b: Int, a: Int), _ ref: (r: Int, g: Int, b: Int, a: Int)) -> Bool {
            abs(c.r - ref.r) <= tol && abs(c.g - ref.g) <= tol
                && abs(c.b - ref.b) <= tol && abs(c.a - ref.a) <= tol
        }

        // Choose the border reference color from the four corners (majority agreement if present).
        let corners = [px(0, 0), px(w - 1, 0), px(0, h - 1), px(w - 1, h - 1)]
        var ref = corners[0]
        var bestCount = 0
        for candidate in corners {
            let count = corners.filter { matches($0, candidate) }.count
            if count > bestCount {
                bestCount = count
                ref = candidate
            }
        }

        let rLo = max(0, ref.r - tol), rHi = min(255, ref.r + tol)
        let gLo = max(0, ref.g - tol), gHi = min(255, ref.g + tol)
        let bLo = max(0, ref.b - tol), bHi = min(255, ref.b + tol)
        let aLo = max(0, ref.a - tol), aHi = min(255, ref.a + tol)
        let alphaMustMatch = !opaqueAlpha || aHi < 255

        @inline(__always)
        func matchesOffset(_ i: Int) -> Bool {
            let r = Int(unsafe ptr[i])
            if r < rLo || r > rHi { return false }
            let g = Int(unsafe ptr[i &+ 1])
            if g < gLo || g > gHi { return false }
            let b = Int(unsafe ptr[i &+ 2])
            if b < bLo || b > bHi { return false }
            if alphaMustMatch {
                let a = opaqueAlpha ? 255 : Int(unsafe ptr[i &+ 3])
                if a < aLo || a > aHi { return false }
            }
            return true
        }

        func isUniformRow(_ y: Int) -> Bool {
            let base = y * rowBytes
            var i = base
            let end = base + w * 4
            while i < end {
                if !matchesOffset(i) { return false }
                i &+= 4
            }
            return true
        }
        func isUniformCol(_ x: Int, yRange: Range<Int>) -> Bool {
            let xOff = x * 4
            for y in yRange {
                if !matchesOffset(y * rowBytes + xOff) { return false }
            }
            return true
        }

        var top = 0
        while top < h && isUniformRow(top) { top += 1 }
        guard top < h else { return nil }

        var bottom = h - 1
        while bottom > top && isUniformRow(bottom) { bottom -= 1 }

        let yRange = top..<(bottom + 1)
        var left = 0
        while left < w && isUniformCol(left, yRange: yRange) { left += 1 }

        var right = w - 1
        while right > left && isUniformCol(right, yRange: yRange) { right -= 1 }

        let trimmedW = right - left + 1
        let trimmedH = bottom - top + 1
        guard trimmedW >= minimumSide, trimmedH >= minimumSide else { return nil }
        guard left > 0 || top > 0 || trimmedW < w || trimmedH < h else { return nil }
        return PixelRect(x: left, y: top, width: trimmedW, height: trimmedH)
    }
}
