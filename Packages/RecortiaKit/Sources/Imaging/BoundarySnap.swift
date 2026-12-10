import CoreGraphics
import Domain
import Foundation

/// Clean-room pixel-boundary snapping for frozen region selections.
/// Scans perpendicular to each of the four sides of a rough selection across the central 70%
/// span (so rounded corners do not hide a card's edges) and returns a tightened box when strong,
/// spatially coherent RGB step edges exist within the bounded search band.
public enum BoundarySnap {
    /// Minimum mean per-channel RGB contrast (`|dR| + |dG| + |dB|`) to count a pixel boundary.
    static let minimumEdgeContrast = 48
    /// Minimum fraction of sampled positions along a side that must agree on an edge.
    static let minimumSupportFraction = 0.55

    /// Refines `selection` (in top-left pixel coordinates of `image`) toward nearby UI card or
    /// dialog edges. Returns `nil` if the image cannot be read canonically or no edge improves.
    public static func tightenedRect(
        around selection: PixelRect, in image: CGImage, minimumSide: Int = 16
    ) -> PixelRect? {
        guard image.width > 0, image.height > 0, minimumSide >= 4 else { return nil }
        let bounds = PixelRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let clipped = selection.clipped(to: bounds),
            clipped.width >= minimumSide, clipped.height >= minimumSide
        else { return nil }

        // Direct tight-packed canonical path (SEC-34), falling back to a canonical raster copy.
        let canonicalBytes: Data
        let width = image.width
        let height = image.height
        if let direct = canonicalTightPixels(of: image) {
            canonicalBytes = direct
        } else if let raster = try? RenderRaster(image: image) {
            canonicalBytes = raster.bytes
        } else {
            return nil
        }

        return unsafe canonicalBytes.withUnsafeBytes { raw -> PixelRect? in
            guard let base = unsafe raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let searchX = min(120, max(24, clipped.width * 3 / 10))
            let searchY = min(120, max(24, clipped.height * 3 / 10))

            let spanYStart = clipped.y + (clipped.height * 15) / 100
            let spanYEnd = max(spanYStart + 1, clipped.maxY - (clipped.height * 15) / 100)
            let spanXStart = clipped.x + (clipped.width * 15) / 100
            let spanXEnd = max(spanXStart + 1, clipped.maxX - (clipped.width * 15) / 100)

            let newMinX =
                unsafe bestVerticalEdge(
                    around: clipped.x, search: searchX, yRange: spanYStart..<spanYEnd,
                    width: width, bytes: base) ?? clipped.x
            let newMaxX =
                unsafe bestVerticalEdge(
                    around: clipped.maxX, search: searchX, yRange: spanYStart..<spanYEnd,
                    width: width, bytes: base) ?? clipped.maxX
            let newMinY =
                unsafe bestHorizontalEdge(
                    around: clipped.y, search: searchY, xRange: spanXStart..<spanXEnd,
                    width: width, height: height, bytes: base) ?? clipped.y
            let newMaxY =
                unsafe bestHorizontalEdge(
                    around: clipped.maxY, search: searchY, xRange: spanXStart..<spanXEnd,
                    width: width, height: height, bytes: base) ?? clipped.maxY

            guard newMaxX - newMinX >= minimumSide, newMaxY - newMinY >= minimumSide else { return nil }
            let result = PixelRect(x: newMinX, y: newMinY, width: newMaxX - newMinX, height: newMaxY - newMinY)
            return result == clipped ? nil : result
        }
    }

    private static func canonicalTightPixels(of image: CGImage) -> Data? {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
            image.byteOrderInfo == .order32Big,
            (image.alphaInfo == .premultipliedLast || image.alphaInfo == .noneSkipLast),
            let space = RenderRaster.colorSpace, image.colorSpace == space,
            let data = image.dataProvider?.data as Data?
        else { return nil }
        let (rowBytes, rOverflow) = image.width.multipliedReportingOverflow(by: 4)
        let (totalBytes, tOverflow) = rowBytes.multipliedReportingOverflow(by: image.height)
        guard !rOverflow, !tOverflow, image.bytesPerRow == rowBytes, data.count == totalBytes else { return nil }
        return data
    }

    private static func bestVerticalEdge(
        around targetX: Int, search: Int, yRange: Range<Int>, width: Int, bytes: UnsafePointer<UInt8>
    ) -> Int? {
        let minX = max(1, targetX - search)
        let maxX = min(width - 1, targetX + search)
        guard minX <= maxX else { return nil }
        let stepY = max(1, yRange.count / 96)
        var bestX: Int?
        var bestScore = 0.0
        for x in minX...maxX {
            var strong = 0
            var total = 0
            var sumDiff = 0
            var y = yRange.lowerBound
            while y < yRange.upperBound {
                let left = (y * width + (x - 1)) * 4
                let right = (y * width + x) * 4
                let diff =
                    abs(Int(unsafe bytes[left]) - Int(unsafe bytes[right]))
                    + abs(Int(unsafe bytes[left + 1]) - Int(unsafe bytes[right + 1]))
                    + abs(Int(unsafe bytes[left + 2]) - Int(unsafe bytes[right + 2]))
                if diff >= minimumEdgeContrast { strong += 1 }
                sumDiff += diff
                total += 1
                y += stepY
            }
            guard total > 0, Double(strong) / Double(total) >= minimumSupportFraction else { continue }
            let meanDiff = Double(sumDiff) / Double(total)
            // Prefer stronger contrast and closer edges to the user's rough selection.
            let proximity = 1.0 / (1.0 + Double(abs(x - targetX)) / 24.0)
            let score = meanDiff * proximity
            if score > bestScore {
                bestScore = score
                bestX = x
            }
        }
        return bestX
    }

    private static func bestHorizontalEdge(
        around targetY: Int, search: Int, xRange: Range<Int>, width: Int, height: Int, bytes: UnsafePointer<UInt8>
    ) -> Int? {
        let minY = max(1, targetY - search)
        let maxY = min(height - 1, targetY + search)
        guard minY <= maxY else { return nil }
        let stepX = max(1, xRange.count / 96)
        var bestY: Int?
        var bestScore = 0.0
        for y in minY...maxY {
            var strong = 0
            var total = 0
            var sumDiff = 0
            var x = xRange.lowerBound
            while x < xRange.upperBound {
                let above = ((y - 1) * width + x) * 4
                let below = (y * width + x) * 4
                let diff =
                    abs(Int(unsafe bytes[above]) - Int(unsafe bytes[below]))
                    + abs(Int(unsafe bytes[above + 1]) - Int(unsafe bytes[below + 1]))
                    + abs(Int(unsafe bytes[above + 2]) - Int(unsafe bytes[below + 2]))
                if diff >= minimumEdgeContrast { strong += 1 }
                sumDiff += diff
                total += 1
                x += stepX
            }
            guard total > 0, Double(strong) / Double(total) >= minimumSupportFraction else { continue }
            let meanDiff = Double(sumDiff) / Double(total)
            let proximity = 1.0 / (1.0 + Double(abs(y - targetY)) / 24.0)
            let score = meanDiff * proximity
            if score > bestScore {
                bestScore = score
                bestY = y
            }
        }
        return bestY
    }
}
