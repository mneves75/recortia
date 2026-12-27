import CoreGraphics
import CoreText
import Domain
import Foundation

/// Draws annotations in document space. The editor canvas and the export renderer both call
/// this, so preview and export geometry cannot drift apart (FR-13, EXP-01).
///
/// The context must already map document space with a top-left origin and y growing downward.
/// Font smoothing is disabled while drawing so the output does not depend on the display.
public enum AnnotationRenderer {
    /// Paints only the passive decoration, in document space, with the annotation's opacity.
    public static func drawTextBackground(
        _ text: Annotation.TextContent, style: Annotation.Style, in context: CGContext
    ) throws(RenderError) {
        let layout: TextLayout.Operation
        do { layout = try TextLayout.operation(for: text, style: style) } catch {
            throw .textLayoutFailed(error)
        }
        guard !text.string.isEmpty, style.opacity > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldAntialias(true)
        context.setAlpha(min(style.opacity, 1))
        drawTextBackground(text, style: style, metrics: layout.metrics, in: context)
    }

    public static func draw(_ annotations: [Annotation], in context: CGContext) throws(RenderError) {
        for annotation in annotations {
            guard hasFiniteValues(annotation) else {
                if case .text = annotation.kind { throw .textLayoutFailed(.invalidGeometry) }
                if case .arrow = annotation.kind { throw .invalidGeometry }
                continue
            }
            try draw(annotation, in: context)
        }
    }

    /// Whether every coordinate and style value is finite and sensible, and an arrow has a layout.
    /// `draw` rejects invalid text and arrows and skips other invalid annotations.
    static func isDrawable(_ annotation: Annotation) -> Bool {
        guard hasFiniteValues(annotation) else { return false }
        if case .arrow = annotation.kind { return (try? ArrowLayout.make(for: annotation)) != nil }
        return true
    }

    private static func hasFiniteValues(_ annotation: Annotation) -> Bool {
        let style = annotation.style
        guard style.lineWidth.isFinite, style.lineWidth >= 0, style.opacity.isFinite else { return false }
        let points: [Point<DocumentSpace>]
        switch annotation.kind {
        case .text(let text):
            guard text.fontSize.isFinite, text.fontSize > 0, text.maxWidth.map({ $0.isFinite && $0 > 0 }) ?? true else {
                return false
            }
            points = [text.origin]
        case .arrow(let start, let end, let control, _):
            points = [start, end] + (control.map { [$0] } ?? [])
        case .line(let start, let end):
            points = [start, end]
        case .rectangle(let rect), .ellipse(let rect):
            guard rect.size.width.isFinite, rect.size.height.isFinite, rect.width >= 0, rect.height >= 0 else {
                return false
            }
            points = [rect.origin]
        case .freehand(let list, _), .highlighter(let list, _):
            points = list
        case .step(let center, _, _):
            points = [center]
        }
        return points.allSatisfy(\.isFinite)
    }

    private static func draw(_ annotation: Annotation, in context: CGContext) throws(RenderError) {
        let style = annotation.style
        let opacity = min(max(style.opacity, 0), 1)
        guard opacity > 0 else { return }
        let textLayout = try makeTextLayout(for: annotation)
        // An arrow that cannot be laid out fails the render: an export never drops it silently.
        let arrowLayout: ArrowLayout? =
            if case .arrow = annotation.kind { try ArrowLayout.make(for: annotation) } else { nil }
        let prepared = PreparedAnnotation(
            textLayout: textLayout, arrowLayout: arrowLayout, strokePath: makeStrokePath(for: annotation))
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldSmoothFonts(false)
        context.setShouldAntialias(true)
        let isHighlighter =
            if case .highlighter = annotation.kind { true } else { false }
        if isHighlighter {
            // Multiply blending preserves dark text contrast under translucent highlight ink (G-07).
            context.setBlendMode(.multiply)
        }
        let layered = opacity < 1
        if layered {
            beginAnnotationLayer(
                for: annotation, opacity: opacity, isHighlighter: isHighlighter, prepared: prepared, in: context)
        }
        defer { if layered { context.endTransparencyLayer() } }
        let stroke = style.stroke.cgColor
        context.setStrokeColor(stroke)
        context.setFillColor(stroke)
        context.setLineWidth(style.lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        drawAnnotationKind(annotation, prepared: prepared, in: context)
    }

    private struct PreparedAnnotation {
        let textLayout: TextLayout.Operation?
        let arrowLayout: ArrowLayout?
        let strokePath: CGPath?
    }

    private static func makeTextLayout(for annotation: Annotation) throws(RenderError) -> TextLayout.Operation? {
        guard case .text(let text) = annotation.kind else { return nil }
        do { return try TextLayout.operation(for: text, style: annotation.style) } catch {
            throw .textLayoutFailed(error)
        }
    }

    private static func makeStrokePath(for annotation: Annotation) -> CGPath? {
        switch annotation.kind {
        case .freehand(let points, let smoothed), .highlighter(let points, let smoothed):
            return points.count > 1 ? StrokePath.make(points, smoothed: smoothed == true) : nil
        default:
            return nil
        }
    }

    private static func beginAnnotationLayer(
        for annotation: Annotation, opacity: Double, isHighlighter: Bool, prepared: PreparedAnnotation,
        in context: CGContext
    ) {
        // One transparency layer per annotation, bounded to its ink rect so overlapping parts
        // do not double up without allocating a full-canvas offscreen buffer.
        context.setAlpha(opacity)
        if let bounds = transparencyLayerBounds(for: annotation, prepared: prepared) {
            context.beginTransparencyLayer(in: bounds, auxiliaryInfo: nil)
        } else {
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        if isHighlighter {
            // Inside the transparency layer, stroke normally; the layer itself blends via multiply.
            context.setBlendMode(.normal)
        }
    }

    private static func drawAnnotationKind(
        _ annotation: Annotation, prepared: PreparedAnnotation, in context: CGContext
    ) {
        let style = annotation.style
        switch annotation.kind {
        case .text(let text):
            if !text.string.isEmpty, let textLayout = prepared.textLayout {
                drawTextBackground(text, style: style, metrics: textLayout.metrics, in: context)
                textLayout.draw(in: context)
            }
        case .arrow:
            // One filled union, so a translucent color covers the shaft/head overlap once.
            if let arrowLayout = prepared.arrowLayout {
                if style.hasContrastOutline { drawArrowHalo(arrowLayout.inkPath, style: style, in: context) }
                context.addPath(arrowLayout.inkPath)
                context.fillPath()
            }
        case .line(let start, let end):
            if style.hasContrastOutline, style.lineWidth > 0 {
                drawStrokeHalo([start, end], path: nil, style: style, in: context)
            }
            context.addLines(between: [start.cg, end.cg])
            context.strokePath()
        case .rectangle(let rect):
            let path = CGMutablePath()
            path.addRect(rect.cg)
            drawShape(path, style: style, in: context)
        case .ellipse(let rect):
            let path = CGMutablePath()
            path.addEllipse(in: rect.cg)
            drawShape(path, style: style, in: context)
        case .freehand(let points, _):
            drawStroke(
                points, path: prepared.strokePath, style: style, usesHalo: style.hasContrastOutline, in: context)
        case .highlighter(let points, _):
            drawStroke(points, path: prepared.strokePath, style: style, usesHalo: false, in: context)
        case .step(let center, let number, let stepStyle):
            drawStep(
                center: center.cg, number: number, radius: annotation.stepRadius, style: style,
                stepStyle: stepStyle ?? .filled, in: context)
        }
    }

    private static func transparencyLayerBounds(
        for annotation: Annotation, prepared: PreparedAnnotation
    ) -> CGRect? {
        let style = annotation.style
        let haloPad = style.hasContrastOutline ? Annotation.Style.contrastHaloPadding(for: style.lineWidth) : 0
        let strokePad = max(style.lineWidth, 1) / 2 + 2 + haloPad
        let raw: CGRect
        switch annotation.kind {
        case .text(let text):
            guard !text.string.isEmpty, let metrics = prepared.textLayout?.metrics else { return nil }
            let base = metrics.backgroundFrame.map { metrics.frame.cg.union($0.cg) } ?? metrics.frame.cg
            let pad = max(style.lineWidth, 2) + 4
            raw = base.insetBy(dx: -pad, dy: -pad)
        case .arrow:
            guard let arrowLayout = prepared.arrowLayout else { return nil }
            let pad = 2 + haloPad
            raw = arrowLayout.inkPath.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad)
        case .line(let start, let end):
            let minX = min(start.x, end.x), minY = min(start.y, end.y)
            let maxX = max(start.x, end.x), maxY = max(start.y, end.y)
            raw = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                .insetBy(dx: -strokePad, dy: -strokePad)
        case .rectangle(let rect), .ellipse(let rect):
            raw = rect.cg.insetBy(dx: -strokePad, dy: -strokePad)
        case .freehand(let points, _), .highlighter(let points, _):
            if let strokePath = prepared.strokePath {
                raw = strokePath.boundingBoxOfPath.insetBy(dx: -strokePad, dy: -strokePad)
            } else if let first = points.first {
                raw = CGRect(
                    x: first.x - strokePad, y: first.y - strokePad, width: 2 * strokePad, height: 2 * strokePad)
            } else {
                return nil
            }
        case .step(let center, _, _):
            let pad = annotation.stepRadius + max(annotation.stepRadius * 0.6, 8) + haloPad
            raw = CGRect(x: center.x - pad, y: center.y - pad, width: 2 * pad, height: 2 * pad)
        }
        guard !raw.isNull, !raw.isEmpty,
            raw.origin.x.isFinite, raw.origin.y.isFinite, raw.size.width.isFinite, raw.size.height.isFinite
        else { return nil }
        return raw
    }

    private static func drawTextBackground(
        _ text: Annotation.TextContent, style: Annotation.Style, metrics: TextLayoutMetrics, in context: CGContext
    ) {
        guard let background = metrics.backgroundFrame,
            let fill = style.fill ?? (text.resolvedAppearance.isBoxed ? .white : nil)
        else { return }
        context.setFillColor(fill.cgColor)
        if metrics.cornerRadius > 0 {
            let path = CGMutablePath()
            path.addRoundedRect(
                in: background.cg, cornerWidth: metrics.cornerRadius, cornerHeight: metrics.cornerRadius)
            context.addPath(path)
            context.fillPath()
        } else {
            context.fill(background.cg)
        }
    }

    private static func haloStrokeColor(for style: Annotation.Style) -> CGColor {
        Annotation.Style.contrastHaloColor(for: style.stroke).withAlpha(style.stroke.a).cgColor
    }

    private static func drawArrowHalo(_ inkPath: CGPath, style: Annotation.Style, in context: CGContext) {
        let haloPad = Annotation.Style.contrastHaloPadding(for: style.lineWidth)
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(haloStrokeColor(for: style))
        context.setLineWidth(2 * haloPad)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.addPath(inkPath)
        context.strokePath()
    }

    private static func drawStrokeHalo(
        _ points: [Point<DocumentSpace>], path: CGPath?, style: Annotation.Style, in context: CGContext
    ) {
        let haloPad = Annotation.Style.contrastHaloPadding(for: style.lineWidth)
        context.saveGState()
        defer { context.restoreGState() }
        let haloColor = haloStrokeColor(for: style)
        if let path {
            context.setStrokeColor(haloColor)
            context.setLineWidth(style.lineWidth + 2 * haloPad)
            context.addPath(path)
            context.strokePath()
        } else if points.count == 2 {
            context.setStrokeColor(haloColor)
            context.setLineWidth(style.lineWidth + 2 * haloPad)
            context.addLines(between: [points[0].cg, points[1].cg])
            context.strokePath()
        }
    }

    private static func drawShape(_ path: CGPath, style: Annotation.Style, in context: CGContext) {
        if style.hasContrastOutline {
            let haloPad = Annotation.Style.contrastHaloPadding(for: style.lineWidth)
            let haloWidth =
                style.lineWidth > 0 ? style.lineWidth + 2 * haloPad : (style.fill != nil ? 2 * haloPad : 0)
            if haloWidth > 0 {
                context.saveGState()
                context.setStrokeColor(haloStrokeColor(for: style))
                context.setLineWidth(haloWidth)
                context.addPath(path)
                context.strokePath()
                context.restoreGState()
            }
        }
        if let fill = style.fill {
            context.setFillColor(fill.cgColor)
            context.addPath(path)
            context.fillPath()
        }
        guard style.lineWidth > 0 else { return }
        context.addPath(path)
        context.strokePath()
    }

    private static func drawStroke(
        _ points: [Point<DocumentSpace>], path: CGPath?, style: Annotation.Style, usesHalo: Bool, in context: CGContext
    ) {
        guard let first = points.first else { return }
        let haloPad = Annotation.Style.contrastHaloPadding(for: style.lineWidth)
        if points.count == 1 {
            let r = max(style.lineWidth, 1) / 2
            if usesHalo {
                let outer = r + haloPad
                context.saveGState()
                context.setFillColor(haloStrokeColor(for: style))
                context.fillEllipse(
                    in: CGRect(x: first.x - outer, y: first.y - outer, width: 2 * outer, height: 2 * outer))
                context.restoreGState()
            }
            context.fillEllipse(in: CGRect(x: first.x - r, y: first.y - r, width: 2 * r, height: 2 * r))
            return
        }
        guard let path else { return }
        if usesHalo, style.lineWidth > 0 {
            drawStrokeHalo(points, path: path, style: style, in: context)
        }
        context.addPath(path)
        context.strokePath()
    }

    private static func drawStep(
        center: CGPoint, number: Int, radius: Double, style: Annotation.Style, stepStyle: Annotation.StepStyle,
        in context: CGContext
    ) {
        let accent = style.fill ?? style.stroke
        let disc = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        if style.hasContrastOutline {
            let haloPad = Annotation.Style.contrastHaloPadding(for: style.lineWidth)
            let haloAccent = stepStyle == .outlined ? RGBA.white : accent
            let outerHalo = Annotation.Style.contrastHaloColor(for: haloAccent).withAlpha(style.stroke.a)
            context.saveGState()
            context.setStrokeColor(outerHalo.cgColor)
            context.setLineWidth(haloPad)
            context.strokeEllipse(in: disc.insetBy(dx: -haloPad / 2, dy: -haloPad / 2))
            context.restoreGState()
        }
        let textColor: RGBA
        let backingAlpha: UInt8
        switch stepStyle {
        case .filled:
            context.setFillColor(accent.cgColor)
            context.fillEllipse(in: disc)
            // WCAG 2 relative luminance of the sRGB fill; the numeral takes the higher-contrast extreme.
            let luminance = accent.relativeLuminance
            textColor = (luminance + 0.05) / 0.05 > 1.05 / (luminance + 0.05) ? .black : .white
            backingAlpha = accent.a
        case .outlined:
            let ringWidth = max(2.5, radius * 0.18)
            context.setFillColor(RGBA.white.cgColor)
            context.fillEllipse(in: disc)
            context.setStrokeColor(accent.cgColor)
            context.setLineWidth(ringWidth)
            context.strokeEllipse(in: disc.insetBy(dx: ringWidth / 2, dy: ringWidth / 2))
            // Keep the numeral readable on the white backing disc even for bright accent colors.
            let contrastOnWhite = 1.05 / (accent.relativeLuminance + 0.05)
            textColor = contrastOnWhite >= 3.0 ? RGBA(r: accent.r, g: accent.g, b: accent.b, a: 255) : .black
            backingAlpha = 255
        }
        let font =
            CTFontCreateUIFontForLanguage(.emphasizedSystem, radius * 1.1, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, radius * 1.1, nil)
        guard let line = makeLine(String(number), font: font, color: textColor, outline: nil) else { return }
        // A translucent fill shows an unknown background, so the numeral sits on an opposite-color
        // outline, stroked first so the fill on top keeps the glyph's full width.
        let halo =
            backingAlpha < 255
            ? makeLine(String(number), font: font, color: textColor, outline: textColor == .black ? .white : .black)
            : nil
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        // The inout pointers are valid for the call only, and Core Text writes one value through each.
        let width = unsafe CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        context.saveGState()
        context.translateBy(x: center.x - width / 2, y: center.y + (ascent - descent) / 2)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        if let halo {
            CTLineDraw(halo, context)
            context.textPosition = .zero
        }
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func makeLine(_ string: String, font: CTFont, color: RGBA, outline: RGBA?) -> CTLine? {
        var attributes: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color.cgColor]
        if let outline {
            // A positive width strokes without filling; the width is a percentage of the font size.
            attributes[kCTStrokeWidthAttributeName] = 24.0
            attributes[kCTStrokeColorAttributeName] = outline.cgColor
        }
        guard let attributed = CFAttributedStringCreate(nil, string as CFString, attributes as CFDictionary) else {
            return nil
        }
        return CTLineCreateWithAttributedString(attributed)
    }

}

extension Point {
    var cg: CGPoint { CGPoint(x: x, y: y) }
}

extension Rect {
    var cg: CGRect { CGRect(x: origin.x, y: origin.y, width: size.width, height: size.height) }
}
