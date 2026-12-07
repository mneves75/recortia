import Foundation

/// The ratio a framed output keeps (FR-13). Presets are named by their ratio only.
public enum FramingAspect: String, Hashable, Sendable, Codable, CaseIterable {
    case free
    case square
    case portrait4x5
    case landscape4x3
    case landscape16x9
    case portrait9x16
    case landscape3x2

    /// Width and height of the ratio in lowest terms; nil for Free.
    public var ratio: (width: Int, height: Int)? {
        switch self {
        case .free: nil
        case .square: (1, 1)
        case .portrait4x5: (4, 5)
        case .landscape4x3: (4, 3)
        case .landscape16x9: (16, 9)
        case .portrait9x16: (9, 16)
        case .landscape3x2: (3, 2)
        }
    }
}

/// Optional offset and scale applied to the framed content card inside the output frame (FR-13).
/// Enables bleed presets (pushing a screenshot off an edge) and free social-post positioning.
public struct FramingPlacement: Hashable, Sendable, Codable {
    public static let offsetRange: ClosedRange<Double> = -1.5...1.5
    public static let scaleRange: ClosedRange<Double> = 0.25...3.0

    /// Horizontal offset as a fraction of the content width (`0` = centered, positive = right).
    public var offsetX: Double
    /// Vertical offset as a fraction of the content height (`0` = centered, positive = down).
    public var offsetY: Double
    /// Uniform scale around the content center (`1` = 100%).
    public var scale: Double

    public init(offsetX: Double = 0, offsetY: Double = 0, scale: Double = 1) {
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.scale = scale
    }

    public static let centered = FramingPlacement()
    public var isCentered: Bool { offsetX == 0 && offsetY == 0 && scale == 1 }

    public var isValid: Bool {
        offsetX.isFinite && offsetY.isFinite && scale.isFinite
            && Self.offsetRange.contains(offsetX)
            && Self.offsetRange.contains(offsetY)
            && Self.scaleRange.contains(scale)
    }

    public enum Preset: String, CaseIterable, Hashable, Sendable {
        case centered
        case bleedRight
        case bleedLeft
        case bleedBottom
        case bleedTop

        public var placement: FramingPlacement {
            switch self {
            case .centered: .centered
            case .bleedRight: FramingPlacement(offsetX: 0.24, offsetY: 0, scale: 1.08)
            case .bleedLeft: FramingPlacement(offsetX: -0.24, offsetY: 0, scale: 1.08)
            case .bleedBottom: FramingPlacement(offsetX: 0, offsetY: 0.22, scale: 1.08)
            case .bleedTop: FramingPlacement(offsetX: 0, offsetY: -0.22, scale: 1.08)
            }
        }
    }
}

/// Exact horizontal column partition for splitting a sanitized export into 2, 3, or 4 carousel slices (FR-13).
public struct CarouselSlicePlan: Hashable, Sendable {
    public static let validCounts: ClosedRange<Int> = 2...4
    public let count: Int
    public let slices: [PixelRect]

    public static func horizontal(for size: PixelSize, count: Int) -> CarouselSlicePlan? {
        guard validCounts.contains(count), size.width >= count, size.height > 0 else { return nil }
        var rects: [PixelRect] = []
        rects.reserveCapacity(count)
        for index in 0..<count {
            let x0 = (index * size.width) / count
            let x1 = ((index + 1) * size.width) / count
            guard x1 > x0 else { return nil }
            rects.append(PixelRect(x: x0, y: 0, width: x1 - x0, height: size.height))
        }
        return CarouselSlicePlan(count: count, slices: rects)
    }
}

/// Where the content sits inside a framed output with a fixed aspect preset (FR-13, G-08).
public enum FramingAlignment: String, Hashable, Sendable, Codable, CaseIterable {
    case topLeft, top, topRight
    case left, center, right
    case bottomLeft, bottom, bottomRight

    /// Horizontal anchor in `0...1` (0 = left, 0.5 = centered, 1 = right).
    public var horizontalFraction: Double {
        switch self {
        case .topLeft, .left, .bottomLeft: 0
        case .top, .center, .bottom: 0.5
        case .topRight, .right, .bottomRight: 1
        }
    }

    /// Vertical anchor in `0...1` (0 = top, 0.5 = centered, 1 = bottom).
    public var verticalFraction: Double {
        switch self {
        case .topLeft, .top, .topRight: 0
        case .left, .center, .right: 0.5
        case .bottomLeft, .bottom, .bottomRight: 1
        }
    }
}

/// Where the content sits in the framed output (FR-13), in output pixels.
public struct OutputFrame: Hashable, Sendable {
    public let pixelSize: PixelSize
    /// The content's top-left corner, before any balance shift.
    public let contentOriginX: Double
    public let contentOriginY: Double

    public init(pixelSize: PixelSize, contentOriginX: Double, contentOriginY: Double) {
        self.pixelSize = pixelSize
        self.contentOriginX = contentOriginX
        self.contentOriginY = contentOriginY
    }
}

extension Presentation {
    /// A saved framing stays within the inspector's ranges and uses only finite values.
    public var validSavedFraming: Presentation? {
        let range = 0.0...512
        guard range.contains(padding), range.contains(cornerRadius),
            border?.isValid != false, watermark?.isValid != false,
            inset?.isValid != false, placement.isValid
        else { return nil }
        if case .image = background { return nil }
        if case .blurredCapture = background { return nil }
        if let shadow {
            guard shadow.radius.isFinite, shadow.radius >= 0, shadow.offsetY.isFinite, shadow.opacity.isFinite else {
                return nil
            }
        }
        if case .linearGradient(_, _, let angle) = background, !angle.isFinite { return nil }
        return self
    }

    /// The built-in background swatches: six solid colours, then four gradients.
    public static let backgroundSwatches: [Background] = [
        .solid(RGBA(r: 255, g: 255, b: 255)),
        .solid(RGBA(r: 229, g: 229, b: 234)),
        .solid(RGBA(r: 72, g: 72, b: 74)),
        .solid(RGBA(r: 28, g: 28, b: 30)),
        .solid(RGBA(r: 10, g: 132, b: 255)),
        .solid(RGBA(r: 48, g: 209, b: 88)),
        .linearGradient(from: RGBA(r: 99, g: 99, b: 102), to: RGBA(r: 44, g: 44, b: 46), angleDegrees: 135),
        .linearGradient(from: RGBA(r: 100, g: 210, b: 255), to: RGBA(r: 10, g: 132, b: 255), angleDegrees: 135),
        .linearGradient(from: RGBA(r: 255, g: 214, b: 10), to: RGBA(r: 255, g: 69, b: 58), angleDegrees: 135),
        .radialGradient(center: RGBA(r: 242, g: 242, b: 247), edge: RGBA(r: 142, g: 142, b: 147)),
    ]
}
