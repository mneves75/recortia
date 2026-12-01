import CoreGraphics
import Domain
import Foundation

/// Result of scanning outward from a point to the nearest contrast edges on a sanitized raster (G-04).
public struct EdgeRulerMeasurement: Hashable, Sendable {
    public let originX: Int
    public let originY: Int
    /// Inclusive left edge pixel x, exclusive right edge pixel x (`horizontalSpan == rightEdge - leftEdge`).
    public let leftEdge: Int
    public let rightEdge: Int
    /// Inclusive top edge pixel y, exclusive bottom edge pixel y (`verticalSpan == bottomEdge - topEdge`).
    public let topEdge: Int
    public let bottomEdge: Int

    public var horizontalSpan: Int { rightEdge - leftEdge }
    public var verticalSpan: Int { bottomEdge - topEdge }

    public init(originX: Int, originY: Int, leftEdge: Int, rightEdge: Int, topEdge: Int, bottomEdge: Int) {
        self.originX = originX
        self.originY = originY
        self.leftEdge = leftEdge
        self.rightEdge = rightEdge
        self.topEdge = topEdge
        self.bottomEdge = bottomEdge
    }
}

/// Scans outward horizontally and vertically from `(x, y)` on a sanitized raster until pixel color
/// diverges beyond `tolerance` (L∞ channel distance), measuring exact UI spacing (G-04).
public enum EdgeRuler {
    public static let defaultTolerance = 18

    public static func measure(
        in image: CGImage, atX x: Int, y: Int, tolerance: Int = defaultTolerance
    ) -> EdgeRulerMeasurement? {
        let w = image.width, h = image.height
        guard x >= 0, x < w, y >= 0, y < h, tolerance >= 0, tolerance <= 255 else { return nil }
        let tol = tolerance

        if RenderRaster.isCanonicalSRGB(image), image.alphaInfo == .premultipliedLast,
            let cfData = image.dataProvider?.data
        {
            let rowBytes = image.bytesPerRow
            let (widthBytes, wOverflow) = w.multipliedReportingOverflow(by: 4)
            let (totalBytes, tOverflow) = widthBytes.multipliedReportingOverflow(by: h)
            if !wOverflow, !tOverflow, rowBytes == widthBytes, CFDataGetLength(cfData) == totalBytes,
                let ptr = unsafe CFDataGetBytePtr(cfData)
            {
                return withExtendedLifetime(cfData) {
                    unsafe scan(ptr: ptr, width: w, height: h, rowBytes: rowBytes, x: x, y: y, tol: tol)
                }
            }
        }
        guard let raster = try? RenderRaster(image: image) else { return nil }
        return unsafe raster.bytes.withUnsafeBytes { raw -> EdgeRulerMeasurement? in
            guard let base = raw.baseAddress else { return nil }
            return unsafe scan(
                ptr: base.assumingMemoryBound(to: UInt8.self), width: w, height: h, rowBytes: w * 4, x: x, y: y,
                tol: tol)
        }
    }

    private static func scan(
        ptr: UnsafePointer<UInt8>, width w: Int, height h: Int, rowBytes: Int, x: Int, y: Int, tol: Int
    ) -> EdgeRulerMeasurement {
        let originOffset = y * rowBytes + x * 4
        let r0 = Int(unsafe ptr[originOffset])
        let g0 = Int(unsafe ptr[originOffset + 1])
        let b0 = Int(unsafe ptr[originOffset + 2])
        let a0 = Int(unsafe ptr[originOffset + 3])

        @inline(__always)
        func similar(_ px: Int, _ py: Int) -> Bool {
            let i = py * rowBytes + px * 4
            return unsafe abs(Int(ptr[i]) - r0) <= tol
                && abs(Int(ptr[i + 1]) - g0) <= tol
                && abs(Int(ptr[i + 2]) - b0) <= tol
                && abs(Int(ptr[i + 3]) - a0) <= tol
        }

        var left = x
        while left > 0 && similar(left - 1, y) { left -= 1 }
        var right = x + 1
        while right < w && similar(right, y) { right += 1 }
        var top = y
        while top > 0 && similar(x, top - 1) { top -= 1 }
        var bottom = y + 1
        while bottom < h && similar(x, bottom) { bottom += 1 }

        return EdgeRulerMeasurement(
            originX: x, originY: y, leftEdge: left, rightEdge: right, topEdge: top, bottomEdge: bottom)
    }
}
