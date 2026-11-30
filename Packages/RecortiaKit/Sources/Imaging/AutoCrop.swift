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
        guard let raster = try? RenderRaster(image: image) else { return nil }
        let tol = tolerance

        return unsafe raster.bytes.withUnsafeBytes { raw -> PixelRect? in
            guard let base = raw.baseAddress else { return nil }
            let ptr = unsafe base.assumingMemoryBound(to: UInt8.self)
            @inline(__always)
            func px(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
                let i = (y * w + x) * 4
                return unsafe (Int(ptr[i]), Int(ptr[i + 1]), Int(ptr[i + 2]), Int(ptr[i + 3]))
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

            func isUniformRow(_ y: Int) -> Bool {
                for x in 0..<w { if !matches(px(x, y), ref) { return false } }
                return true
            }
            func isUniformCol(_ x: Int, yRange: Range<Int>) -> Bool {
                for y in yRange { if !matches(px(x, y), ref) { return false } }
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
}
