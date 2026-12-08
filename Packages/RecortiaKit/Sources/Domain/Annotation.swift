import Foundation

/// An editable annotation drawn above the raster layers (FR-05). Geometry is in document space,
/// never view space, so zoom cannot move a drawn object.
public struct Annotation: Identifiable, Hashable, Sendable, Codable {
    public enum Kind: Hashable, Sendable, Codable {
        case text(TextContent)
        /// `head` nil is the filled head every arrow had before head styles existed.
        case arrow(
            start: Point<DocumentSpace>, end: Point<DocumentSpace>, control: Point<DocumentSpace>? = nil,
            head: ArrowHead? = nil)
        case line(start: Point<DocumentSpace>, end: Point<DocumentSpace>)
        case rectangle(Rect<DocumentSpace>)
        case ellipse(Rect<DocumentSpace>)
        /// `smoothed` true draws the points as a centripetal Catmull–Rom curve (`StrokeSmoothing`);
        /// nil is the polyline every stroke was before smoothing existed.
        case freehand([Point<DocumentSpace>], smoothed: Bool? = nil)
        case highlighter([Point<DocumentSpace>], smoothed: Bool? = nil)
        /// `style` nil is the filled circle every step had before step styles existed (G-09).
        case step(center: Point<DocumentSpace>, number: Int, style: StepStyle? = nil)
    }

    /// How a numbered step marker is drawn (G-09). Nil decodes as `.filled`.
    public enum StepStyle: String, Hashable, Sendable, Codable, CaseIterable {
        case filled
        case outlined
    }

    /// How an arrow ends. Stored on the arrow itself; an arrow decoded without one is `.filled`.
    public enum ArrowHead: String, Hashable, Sendable, Codable, CaseIterable {
        case filled, open, plain, double
    }

    public struct TextContent: Hashable, Sendable, Codable {
        public var origin: Point<DocumentSpace>
        public var string: String
        public var fontSize: Double
        /// Wrap width in document units; nil means no wrapping.
        public var maxWidth: Double?
        public var appearance: TextAppearance? {
            didSet { if appearance == .standard { appearance = nil } }
        }

        public var resolvedAppearance: TextAppearance { appearance ?? .standard }

        public init(
            origin: Point<DocumentSpace>, string: String, fontSize: Double = 24, maxWidth: Double? = nil,
            appearance: TextAppearance? = nil
        ) {
            self.origin = origin
            self.string = string
            self.fontSize = fontSize
            self.maxWidth = maxWidth
            self.appearance = appearance == .standard ? nil : appearance
        }

        private enum CodingKeys: String, CodingKey { case origin, string, fontSize, maxWidth, appearance }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                origin: try values.decode(Point<DocumentSpace>.self, forKey: .origin),
                string: try values.decode(String.self, forKey: .string),
                fontSize: try values.decode(Double.self, forKey: .fontSize),
                maxWidth: try values.decodeIfPresent(Double.self, forKey: .maxWidth),
                appearance: try values.decodeIfPresent(TextAppearance.self, forKey: .appearance))
        }
    }

    public struct Style: Hashable, Sendable, Codable {
        public var stroke: RGBA
        public var fill: RGBA?
        public var lineWidth: Double
        public var opacity: Double
        /// WCAG 2.2 SC 1.4.11 contrast keyline halo around non-text strokes; nil when off so
        /// default-styled encoded annotations stay byte-identical to prior schemas.
        public var contrastOutline: Bool?

        public init(
            stroke: RGBA, fill: RGBA? = nil, lineWidth: Double = 4, opacity: Double = 1,
            contrastOutline: Bool? = nil
        ) {
            self.stroke = stroke
            self.fill = fill
            self.lineWidth = lineWidth
            self.opacity = opacity
            self.contrastOutline = contrastOutline == true ? true : nil
        }

        public var hasContrastOutline: Bool { contrastOutline == true }

        /// Picks `.white` or `.black` maximizing WCAG 2.2 relative-luminance contrast against
        /// `stroke`, guaranteeing >= 4.58:1 adjacent contrast for every sRGB stroke.
        public static func contrastHaloColor(for stroke: RGBA) -> RGBA {
            let luminance = stroke.relativeLuminance
            let whiteContrast = 1.05 / (luminance + 0.05)
            let blackContrast = (luminance + 0.05) / 0.05
            return whiteContrast > blackContrast ? .white : .black
        }

        /// One-sided radial padding added around a stroke of width `lineWidth` when the contrast
        /// halo is enabled.
        public static func contrastHaloPadding(for lineWidth: Double) -> Double {
            let sanitized = lineWidth.isFinite ? max(0, lineWidth) : 0
            return min(max(sanitized * 0.4, 2.0), 4.0)
        }

        public static let `default` = Style(stroke: .red)
        public static let highlighter = Style(stroke: RGBA.yellow, lineWidth: 18, opacity: 0.45)
    }

    public var id: AnnotationID
    public var kind: Kind
    public var style: Style

    public init(id: AnnotationID = AnnotationID(), kind: Kind, style: Style) {
        self.id = id
        self.kind = kind
        self.style = style
    }

    /// Approximate bytes of unique data this annotation stores (points and text dominate). Used to
    /// budget undo memory (FR-04); not an exact allocation size.
    var estimatedByteCost: Int {
        let base = 128
        switch kind {
        case .text(let text): return base + text.string.utf8.count * 2
        case .freehand(let points, _), .highlighter(let points, _):
            return base + points.count * MemoryLayout<Point<DocumentSpace>>.stride
        case .arrow, .line, .rectangle, .ellipse, .step: return base
        }
    }

    /// Radius of a numbered step marker, derived from line width so it scales with style.
    public var stepRadius: Double { max(14, style.lineWidth * 4) }

    /// Platform-independent estimate; authoritative text layout belongs to Imaging.TextLayout.
    public var bounds: Rect<DocumentSpace> {
        switch kind {
        case .text(let text):
            let width = text.maxWidth ?? Double(max(1, text.string.count)) * text.fontSize * 0.6
            let lines = Double(max(1, text.string.split(separator: "\n", omittingEmptySubsequences: false).count))
            return Rect(origin: text.origin, size: Size(width: width, height: lines * text.fontSize * 1.25))
        case .arrow(let start, let end, let control, _):
            return control.map { ArrowCurve.bounds(start: start, end: end, control: $0) }
                ?? Rect(spanning: start, end)
        case .line(let start, let end):
            return Rect(spanning: start, end)
        case .rectangle(let rect), .ellipse(let rect):
            return rect
        case .freehand(let points, _), .highlighter(let points, _):
            return Rect.bounding(points) ?? Rect(origin: .zero, size: Size(width: 0, height: 0))
        case .step(let center, _, _):
            let r = stepRadius
            return Rect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
        }
    }

    public func translated(dx: Double, dy: Double) -> Annotation {
        var copy = self
        switch kind {
        case .text(var text):
            text.origin = text.origin.offset(dx: dx, dy: dy)
            copy.kind = .text(text)
        case .arrow(let start, let end, let control, let head):
            copy.kind = .arrow(
                start: start.offset(dx: dx, dy: dy), end: end.offset(dx: dx, dy: dy),
                control: control?.offset(dx: dx, dy: dy), head: head)
        case .line(let start, let end):
            copy.kind = .line(start: start.offset(dx: dx, dy: dy), end: end.offset(dx: dx, dy: dy))
        case .rectangle(let rect):
            copy.kind = .rectangle(rect.offsetBy(dx: dx, dy: dy))
        case .ellipse(let rect):
            copy.kind = .ellipse(rect.offsetBy(dx: dx, dy: dy))
        case .freehand(let points, let smoothed):
            copy.kind = .freehand(points.map { $0.offset(dx: dx, dy: dy) }, smoothed: smoothed)
        case .highlighter(let points, let smoothed):
            copy.kind = .highlighter(points.map { $0.offset(dx: dx, dy: dy) }, smoothed: smoothed)
        case .step(let center, let number, let style):
            copy.kind = .step(center: center.offset(dx: dx, dy: dy), number: number, style: style)
        }
        return copy
    }

    public func resized(from old: Rect<DocumentSpace>, to new: Rect<DocumentSpace>) -> Annotation {
        guard old.width > 0 || old.height > 0 else {
            return translated(dx: new.minX - old.minX, dy: new.minY - old.minY)
        }
        let sx = old.width > 0 ? new.width / old.width : 1
        let sy = old.height > 0 ? new.height / old.height : 1
        func map(_ p: Point<DocumentSpace>) -> Point<DocumentSpace> {
            Point(x: new.minX + (p.x - old.minX) * sx, y: new.minY + (p.y - old.minY) * sy)
        }
        func mapSegmentPoint(_ p: Point<DocumentSpace>) -> Point<DocumentSpace> {
            // A segment with one empty axis gains extent using progress along its other axis.
            let xFraction = old.width > 0 ? (p.x - old.minX) / old.width : (p.y - old.minY) / old.height
            let yFraction = old.height > 0 ? (p.y - old.minY) / old.height : (p.x - old.minX) / old.width
            return Point(x: new.minX + xFraction * new.width, y: new.minY + yFraction * new.height)
        }
        var copy = self
        switch kind {
        case .text(var text):
            text.origin = map(text.origin)
            text.fontSize = max(6, text.fontSize * sy)
            if let width = text.maxWidth { text.maxWidth = width * sx }
            copy.kind = .text(text)
        case .arrow(let start, let end, let control, let head):
            copy.kind = .arrow(
                start: mapSegmentPoint(start), end: mapSegmentPoint(end), control: control.map(mapSegmentPoint),
                head: head)
        case .line(let start, let end):
            copy.kind = .line(start: mapSegmentPoint(start), end: mapSegmentPoint(end))
        case .rectangle:
            copy.kind = .rectangle(new)
        case .ellipse:
            copy.kind = .ellipse(new)
        case .freehand(let points, let smoothed):
            copy.kind = .freehand(points.map(map), smoothed: smoothed)
        case .highlighter(let points, let smoothed):
            copy.kind = .highlighter(points.map(map), smoothed: smoothed)
        case .step(let center, let number, let style):
            copy.kind = .step(center: map(center), number: number, style: style)
        }
        return copy
    }
}

extension Array where Element == Annotation {
    /// Renumbers step markers sequentially starting at `start` in z-order (FR-05, G-09).
    public func renumberingSteps(startingAt start: Int = 1) -> [Annotation] {
        var next = Swift.min(Swift.max(start, 1), 999)
        return map { annotation in
            guard case .step(let center, _, let style) = annotation.kind else { return annotation }
            var copy = annotation
            copy.kind = .step(center: center, number: next, style: style)
            if next < Int.max { next += 1 }
            return copy
        }
    }

    public var nextStepNumber: Int { nextStepNumber(startingAt: 1) }

    public func nextStepNumber(startingAt start: Int) -> Int {
        let base = Swift.min(Swift.max(start, 1), 999)
        let numbers = compactMap { annotation -> Int? in
            if case .step(_, let n, _) = annotation.kind { return n }
            return nil
        }
        guard let highest = numbers.max() else { return base }
        let incremented = highest < Int.max ? highest + 1 : highest
        return Swift.max(incremented, base)
    }
}
