import CoreText
import Domain
import Foundation

import class AppKit.NSFont
import class AppKit.NSFontDescriptor

public enum TextLayoutError: Error, Equatable, Sendable {
    case invalidGeometry
    /// CTFontCreateUIFontForLanguage returned nil for the system font.
    case unavailableSystemFont(TextAppearance)
    /// NSFontDescriptor.withDesign returned nil.
    case unavailableFontDesign(TextAppearance)
    /// CTFontDescriptorCreateMatchingFontDescriptor returned nil.
    case unavailableFont(TextAppearance)
    /// Core Text created a font other than the one it matched.
    case mismatchedFont(TextAppearance)
    case unmeasurableText
}

/// Geometry only: Core Text objects remain local to each measurement or drawing operation.
public struct TextLayoutMetrics: Hashable, Sendable {
    /// Conservative painted bounds, including glyph fallback, outline and antialiasing fringes.
    public let frame: Rect<DocumentSpace>
    /// The unchanged text origin and wrapping constraint, excluding decoration padding.
    public let contentFrame: Rect<DocumentSpace>
    /// The exact fill geometry; nil when the appearance and style have no background.
    public let backgroundFrame: Rect<DocumentSpace>?
    /// Background corner radius in document units.
    public let cornerRadius: Double
}

/// Stateless public-system-font resolution shared by native editing, selection and export.
public enum TextLayout {
    /// Designed fonts are built from Core Text objects only; `withDesign` just edits the
    /// descriptor's attributes. NSFont's shared cache (`NSFont(descriptor:size:)` and the
    /// descriptor of `NSFont.systemFont(ofSize:)`) returns nil or an incomplete descriptor while
    /// another thread releases fonts (F-1, docs/specs/full-source-review/f1-investigation.md).
    /// Each nullable stage repeats the same call at most twice after a nil, then reports a failure
    /// at that stage.
    public static func nativeFont(for appearance: TextAppearance, size: Double) throws(TextLayoutError) -> NSFont {
        try nativeFont(
            for: appearance, size: size,
            systemFont: { CTFontCreateUIFontForLanguage(.system, $0, nil) },
            withDesign: { $0.withDesign($1) },
            matchingDescriptor: { CTFontDescriptorCreateMatchingFontDescriptor($0 as CTFontDescriptor, nil) })
    }

    static func nativeFont(
        for appearance: TextAppearance, size: Double,
        systemFont: (Double) -> CTFont?,
        withDesign: (NSFontDescriptor, NSFontDescriptor.SystemDesign) -> NSFontDescriptor?,
        matchingDescriptor: (NSFontDescriptor) -> CTFontDescriptor?
    ) throws(TextLayoutError) -> NSFont {
        // Two-sided ink/decorations must have a representable extent before resolving a font.
        guard size.isFinite, size > 0, (size * 2).isFinite else { throw .invalidGeometry }
        let design: NSFontDescriptor.SystemDesign
        switch appearance {
        case .standard, .outlined, .boxed: return NSFont.systemFont(ofSize: size)
        case .rounded, .roundedBoxed: design = .rounded
        case .monospaced, .monospacedBoxed: design = .monospaced
        }
        guard let base = resolveFontValue({ systemFont(size) }) else { throw .unavailableSystemFont(appearance) }
        let baseDescriptor = CTFontCopyFontDescriptor(base) as NSFontDescriptor
        guard let descriptor = resolveFontValue({ withDesign(baseDescriptor, design) }) else {
            throw .unavailableFontDesign(appearance)
        }
        guard let matched = resolveFontValue({ matchingDescriptor(descriptor) }) else {
            throw .unavailableFont(appearance)
        }
        // CTFontCreateWithFontDescriptor never returns nil and falls back to another font, so
        // the result must be the font that was matched.
        let font = CTFontCreateWithFontDescriptor(matched, size, nil)
        guard let name = CTFontDescriptorCopyAttribute(matched, kCTFontNameAttribute) as? String,
            CTFontCopyPostScriptName(font) as String == name
        else { throw .mismatchedFont(appearance) }
        return font as NSFont
    }

    private static func resolveFontValue<Value>(_ resolve: () -> Value?) -> Value? {
        for _ in 0..<3 {
            if let value = resolve() { return value }
        }
        return nil
    }

    public static func metrics(for text: Annotation.TextContent, style: Annotation.Style) throws(TextLayoutError)
        -> TextLayoutMetrics
    {
        try operation(for: text, style: style).metrics
    }

    struct Operation {
        let frame: CTFrame
        let metrics: TextLayoutMetrics

        func draw(in context: CGContext) {
            let content = metrics.contentFrame
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: content.minX, y: content.maxY)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
        }
    }

    static func operation(for text: Annotation.TextContent, style: Annotation.Style) throws(TextLayoutError)
        -> Operation
    {
        guard text.origin.isFinite, text.maxWidth.map({ $0.isFinite && $0 > 0 }) ?? true,
            style.lineWidth.isFinite, style.lineWidth >= 0, style.opacity.isFinite
        else {
            throw .invalidGeometry
        }
        let outlined = text.resolvedAppearance == .outlined
        let percentage = outlined ? style.lineWidth / text.fontSize * 100 : 0
        // A full line width conservatively covers round outline joins and fallback glyphs;
        // image bounds alone omit the outside stroke. Export-pixel tests cover wide strokes.
        let inkPadding = outlined ? style.lineWidth + 1 : 1
        guard percentage.isFinite, (inkPadding * 2).isFinite else { throw .invalidGeometry }
        let framesetter = try makeFramesetter(for: text, style: style, outlined: outlined, percentage: percentage)
        let constraint = CGSize(
            width: text.maxWidth ?? CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil, constraint, nil)
        let width = text.maxWidth ?? (suggested.width.rounded(.up) + 1)
        let height = suggested.height.rounded(.up) + 1
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw .unmeasurableText }
        let content = Rect<DocumentSpace>(origin: text.origin, size: Size(width: width, height: height))
        guard content.maxX.isFinite, content.maxY.isFinite else { throw .unmeasurableText }
        let path = CGMutablePath()
        path.addRect(CGRect(x: 0, y: 0, width: width, height: height))
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        let visible = CTFrameGetVisibleStringRange(frame)
        guard visible.length == text.string.utf16.count else { throw .unmeasurableText }
        var bounds = try inkBounds(for: frame, content: content, inkPadding: inkPadding)
        let background = try textBackground(for: text, style: style, content: content, into: &bounds)
        return Operation(
            frame: frame,
            metrics: TextLayoutMetrics(
                frame: bounds, contentFrame: content, backgroundFrame: background,
                cornerRadius: text.resolvedAppearance == .roundedBoxed ? text.fontSize * 0.2 : 0))
    }

    private static func makeFramesetter(
        for text: Annotation.TextContent, style: Annotation.Style, outlined: Bool, percentage: Double
    ) throws(TextLayoutError) -> CTFramesetter {
        let font = try nativeFont(for: text.resolvedAppearance, size: text.fontSize) as CTFont
        var attributes: [CFString: Any] = [
            kCTFontAttributeName: font, kCTForegroundColorAttributeName: style.stroke.cgColor,
        ]
        if outlined {
            // Core Text's negative percentage requests stroke plus fill; its magnitude is
            // a percentage of font size, rather than a document-space width.
            attributes[kCTForegroundColorAttributeName] = RGBA.white.cgColor
            attributes[kCTStrokeColorAttributeName] = style.stroke.cgColor
            attributes[kCTStrokeWidthAttributeName] = -percentage
        }
        guard let attributed = CFAttributedStringCreate(nil, text.string as CFString, attributes as CFDictionary)
        else { throw .unmeasurableText }
        return CTFramesetterCreateWithAttributedString(attributed)
    }

    private static func inkBounds(
        for frame: CTFrame, content: Rect<DocumentSpace>, inkPadding: Double
    ) throws(TextLayoutError) -> Rect<DocumentSpace> {
        guard let lines = CTFrameGetLines(frame) as? [CTLine] else { throw .unmeasurableText }
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        // Length 0 asks for every line, and `origins` has exactly one slot per line.
        unsafe CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var bounds = content
        for (line, origin) in zip(lines, origins) {
            let ink = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
                .union(CTLineGetImageBounds(line, nil))
            guard !ink.isNull, ink.minX.isFinite, ink.minY.isFinite, ink.width.isFinite, ink.height.isFinite else {
                if ink.isNull { continue }
                throw .unmeasurableText
            }
            let painted = Rect<DocumentSpace>(
                x: content.minX + origin.x + ink.minX - inkPadding,
                y: content.maxY - origin.y - ink.maxY - inkPadding,
                width: ink.width + inkPadding * 2, height: ink.height + inkPadding * 2)
            guard painted.minX.isFinite, painted.minY.isFinite, painted.maxX.isFinite, painted.maxY.isFinite else {
                throw .unmeasurableText
            }
            bounds = bounds.union(painted)
        }
        return bounds
    }

    private static func textBackground(
        for text: Annotation.TextContent, style: Annotation.Style, content: Rect<DocumentSpace>,
        into bounds: inout Rect<DocumentSpace>
    ) throws(TextLayoutError) -> Rect<DocumentSpace>? {
        let background: Rect<DocumentSpace>?
        if text.resolvedAppearance.isBoxed {
            let horizontal = text.fontSize * 0.25, vertical = text.fontSize * 0.16
            background = Rect(
                x: content.minX - horizontal, y: content.minY - vertical,
                width: content.width + horizontal * 2, height: content.height + vertical * 2)
        } else {
            background = style.fill == nil ? nil : content
        }
        guard let background else { return nil }
        guard background.minX.isFinite, background.minY.isFinite,
            background.maxX.isFinite, background.maxY.isFinite
        else { throw .unmeasurableText }
        let antialiasedBackground = Rect<DocumentSpace>(
            x: background.minX - 1, y: background.minY - 1,
            width: background.width + 2, height: background.height + 2)
        bounds = bounds.union(antialiasedBackground)
        return background
    }
}
