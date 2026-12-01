import Foundation

/// A transient alignment guide line shown on the editor canvas during a move or resize gesture
/// (G-06). Never exported and never stored in the document.
public struct CanvasSnapGuide: Hashable, Sendable {
    public enum Axis: Hashable, Sendable {
        /// A vertical line at `x = position`, spanning `y` from `start` to `end`.
        case vertical
        /// A horizontal line at `y = position`, spanning `x` from `start` to `end`.
        case horizontal
    }

    public let axis: Axis
    public let position: Double
    public let start: Double
    public let end: Double

    public init(axis: Axis, position: Double, start: Double, end: Double) {
        self.axis = axis
        self.position = position
        self.start = start
        self.end = end
    }
}

/// Magnetic alignment snapping for moving and resizing objects on the editor canvas (G-06).
/// Snaps edges and centers against canvas bounds, canvas centerlines, and sibling objects.
public enum CanvasSnapping {
    /// Default snap reach in document points.
    public static let defaultThreshold = 6.0

    public struct MoveResult: Hashable, Sendable {
        public let dx: Double
        public let dy: Double
        public let guides: [CanvasSnapGuide]
    }

    /// Computes the snap adjustment `(dx, dy)` and alignment guides for moving `moving` across
    /// `canvasSize` with sibling object frames `siblings`.
    public static func snapMove(
        moving: Rect<DocumentSpace>, canvasSize: Size<DocumentSpace>, siblings: [Rect<DocumentSpace>],
        threshold: Double = defaultThreshold
    ) -> MoveResult {
        guard threshold.isFinite, threshold > 0, moving.origin.isFinite, moving.size.width.isFinite,
            moving.size.height.isFinite, canvasSize.width.isFinite, canvasSize.height.isFinite,
            canvasSize.width > 0, canvasSize.height > 0
        else { return MoveResult(dx: 0, dy: 0, guides: []) }

        let canvasRect = Rect<DocumentSpace>(origin: .zero, size: canvasSize)
        var xTargets: [(value: Double, spanMin: Double, spanMax: Double)] = [
            (0, 0, canvasSize.height),
            (canvasSize.width / 2, 0, canvasSize.height),
            (canvasSize.width, 0, canvasSize.height),
        ]
        var yTargets: [(value: Double, spanMin: Double, spanMax: Double)] = [
            (0, 0, canvasSize.width),
            (canvasSize.height / 2, 0, canvasSize.width),
            (canvasSize.height, 0, canvasSize.width),
        ]

        for sibling in siblings
        where sibling.origin.isFinite && sibling.size.width.isFinite && sibling.size.height.isFinite {
            xTargets.append((sibling.minX, sibling.minY, sibling.maxY))
            xTargets.append((sibling.midX, sibling.minY, sibling.maxY))
            xTargets.append((sibling.maxX, sibling.minY, sibling.maxY))
            yTargets.append((sibling.minY, sibling.minX, sibling.maxX))
            yTargets.append((sibling.midY, sibling.minX, sibling.maxX))
            yTargets.append((sibling.maxY, sibling.minX, sibling.maxX))
        }

        let movingX = [moving.minX, moving.midX, moving.maxX]
        let movingY = [moving.minY, moving.midY, moving.maxY]

        var bestDX: (delta: Double, distance: Double, target: Double, spanMin: Double, spanMax: Double)?
        for candidate in movingX {
            for target in xTargets {
                let delta = target.value - candidate
                let dist = abs(delta)
                if dist <= threshold, bestDX == nil || dist < bestDX!.distance {
                    bestDX = (delta, dist, target.value, target.spanMin, target.spanMax)
                }
            }
        }

        var bestDY: (delta: Double, distance: Double, target: Double, spanMin: Double, spanMax: Double)?
        for candidate in movingY {
            for target in yTargets {
                let delta = target.value - candidate
                let dist = abs(delta)
                if dist <= threshold, bestDY == nil || dist < bestDY!.distance {
                    bestDY = (delta, dist, target.value, target.spanMin, target.spanMax)
                }
            }
        }

        let dx = bestDX?.delta ?? 0
        let dy = bestDY?.delta ?? 0
        let snappedRect = moving.offsetBy(dx: dx, dy: dy)
        var guides: [CanvasSnapGuide] = []
        if let hit = bestDX {
            let start = max(canvasRect.minY, min(snappedRect.minY, hit.spanMin))
            let end = min(canvasRect.maxY, max(snappedRect.maxY, hit.spanMax))
            guides.append(CanvasSnapGuide(axis: .vertical, position: hit.target, start: start, end: end))
        }
        if let hit = bestDY {
            let start = max(canvasRect.minX, min(snappedRect.minX, hit.spanMin))
            let end = min(canvasRect.maxX, max(snappedRect.maxX, hit.spanMax))
            guides.append(CanvasSnapGuide(axis: .horizontal, position: hit.target, start: start, end: end))
        }
        return MoveResult(dx: dx, dy: dy, guides: guides)
    }

    /// Snaps a single edge coordinate during resize to the nearest canvas or sibling line.
    public static func snapCoordinate(
        _ value: Double, axis: CanvasSnapGuide.Axis, crossMin: Double, crossMax: Double,
        canvasSize: Size<DocumentSpace>, siblings: [Rect<DocumentSpace>], threshold: Double = defaultThreshold
    ) -> (value: Double, guide: CanvasSnapGuide?) {
        guard value.isFinite, threshold.isFinite, threshold > 0,
            canvasSize.width.isFinite, canvasSize.height.isFinite, canvasSize.width > 0, canvasSize.height > 0
        else { return (value, nil) }

        var targets: [(value: Double, spanMin: Double, spanMax: Double)]
        switch axis {
        case .vertical:
            targets = [
                (0, 0, canvasSize.height),
                (canvasSize.width / 2, 0, canvasSize.height),
                (canvasSize.width, 0, canvasSize.height),
            ]
            for s in siblings where s.origin.isFinite && s.size.width.isFinite && s.size.height.isFinite {
                targets.append((s.minX, s.minY, s.maxY))
                targets.append((s.midX, s.minY, s.maxY))
                targets.append((s.maxX, s.minY, s.maxY))
            }
        case .horizontal:
            targets = [
                (0, 0, canvasSize.width),
                (canvasSize.height / 2, 0, canvasSize.width),
                (canvasSize.height, 0, canvasSize.width),
            ]
            for s in siblings where s.origin.isFinite && s.size.width.isFinite && s.size.height.isFinite {
                targets.append((s.minY, s.minX, s.maxX))
                targets.append((s.midY, s.minX, s.maxX))
                targets.append((s.maxY, s.minX, s.maxX))
            }
        }

        var best: (target: Double, dist: Double, spanMin: Double, spanMax: Double)?
        for t in targets {
            let dist = abs(t.value - value)
            if dist <= threshold, best == nil || dist < best!.dist {
                best = (t.value, dist, t.spanMin, t.spanMax)
            }
        }
        guard let hit = best else { return (value, nil) }
        let limit = axis == .vertical ? canvasSize.height : canvasSize.width
        let start = max(0, min(crossMin, hit.spanMin))
        let end = min(limit, max(crossMax, hit.spanMax))
        return (hit.target, CanvasSnapGuide(axis: axis, position: hit.target, start: start, end: end))
    }
}
