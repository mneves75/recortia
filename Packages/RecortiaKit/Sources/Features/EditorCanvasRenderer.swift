import CoreGraphics
import Domain
import Foundation
import Imaging

/// Draws the editable surface in document space in the export renderer's layer order, through
/// the same `AnnotationRenderer`. Opaque masks are drawn last so they cover annotation ink and
/// callout destinations. The editor canvas calls it at any zoom; tests compare it with the
/// export at scale 1 (EXP-01).
public enum EditorCanvasRenderer {
    /// `context` must already map document space with a top-left origin and y growing downward.
    /// `base` is the sanitized `renderBase` output for the whole canvas (any scale); when nil,
    /// nothing is drawn under the annotations, and masks are still drawn opaque. Magnifiers draw
    /// from `calloutBase`, which the caller passes only when it was rendered for the current
    /// privacy epoch, so a magnifier can never enlarge pixels a newer redaction covers.
    public static func draw(
        _ document: Document, base: CGImage?, calloutBase: CGImage?, draft: Annotation? = nil,
        baseInterpolation: CGInterpolationQuality = .none, in context: CGContext
    ) throws(RenderError) {
        let canvas = document.canvasRect.cg
        if let base {
            context.saveGState()
            context.interpolationQuality = baseInterpolation
            DrawingPrimitives.drawUpright(base, in: canvas, context)
            context.restoreGState()
        }
        if !document.annotations.isEmpty || draft != nil {
            var annotations = document.annotations
            if let draft { annotations.append(draft) }
            context.saveGState()
            do {
                defer { context.restoreGState() }
                context.clip(to: canvas)
                try AnnotationRenderer.draw(annotations, in: context)
            }
        }

        // Output-space coverage over vectors, text, and callouts (a mask over a magnifier's
        // destination hides it), rounded outward like the export.
        if !document.callouts.isEmpty {
            drawCallouts(document, base: calloutBase, in: context)
        }
        if !document.masks.isEmpty {
            context.saveGState()
            context.setShouldAntialias(false)
            for mask in document.masks where mask.fill.isOpaque {
                context.setFillColor(mask.fill.cgColor)
                context.fill(EditorGeometry.outwardIntegral(mask.outputRect).cg.intersection(canvas))
            }
            context.restoreGState()
        }
    }

    static func drawCallouts(_ document: Document, base: CGImage?, in context: CGContext) {
        let content = document.contentRect.cg
        for callout in document.callouts {
            switch callout.kind {
            case .spotlight(let rect, let dimOpacity):
                context.saveGState()
                context.clip(to: content)
                context.addRect(content)
                context.addRect(rect.cg)
                context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: min(max(dimOpacity, 0), 1)))
                context.fillPath(using: .evenOdd)
                context.restoreGState()
            case .magnifier(let source, let destination):
                guard source.width > 0, source.height > 0 else { continue }
                if let base {
                    // The magnifier shows the sanitized base within the content rect only, never annotations or itself.
                    context.saveGState()
                    context.clip(to: destination.cg.intersection(content))
                    context.translateBy(x: destination.minX, y: destination.minY)
                    context.scaleBy(x: destination.width / source.width, y: destination.height / source.height)
                    context.translateBy(x: -source.minX, y: -source.minY)
                    context.clip(to: content)
                    context.interpolationQuality = .none
                    DrawingPrimitives.drawUpright(base, in: document.canvasRect.cg, context)
                    context.restoreGState()
                }
                context.saveGState()
                context.clip(to: content)
                context.setStrokeColor(CGColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 0.9))
                context.setLineWidth(1)
                context.stroke(destination.cg)
                context.restoreGState()
            }
        }
    }

}

extension Rect {
    var cg: CGRect { CGRect(x: origin.x, y: origin.y, width: size.width, height: size.height) }
}

/// Caches a viewport-resolution display backing and opacity flag for a sanitized `baseImage`,
/// avoiding repeated full-resolution resampling on every interactive redraw.
///
/// Privacy and staleness invariant (RED-03, H8): every cache entry is keyed by both a monotonic
/// `renderSerial` (bumped on every `baseImage`/`outputPreview` write) and `privacyEpoch` rather
/// than a raw `CGImage` pointer address (which can be recycled across renders), and callers must
/// call `invalidate()` whenever `baseImage` clears, `privacyEpoch` advances, or the window closes
/// so no pre-redaction pixels are ever retained.
public struct EditorCanvasBackingCache {
    private struct BackingKey: Equatable {
        let renderSerial: UInt64
        let privacyEpoch: UInt64
        let targetSize: PixelSize
        let interpolation: CGInterpolationQuality
    }

    private struct OpacityKey: Equatable {
        let renderSerial: UInt64
        let privacyEpoch: UInt64
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)

    private var backing: (key: BackingKey, image: CGImage)?
    private var opacity: (key: OpacityKey, isOpaque: Bool)?

    public init() {}

    #if DEBUG
        internal var hasCachedBacking: Bool { backing != nil }
        internal var hasCachedOpacity: Bool { opacity != nil }
    #endif

    /// Drops all retained backing images and opacity metadata immediately (RED-03).
    public mutating func invalidate() {
        backing = nil
        opacity = nil
    }

    /// Drops cached entries unless they match `renderSerial` and `privacyEpoch`.
    public mutating func sync(base: CGImage?, renderSerial: UInt64, privacyEpoch: UInt64) {
        guard base != nil else {
            invalidate()
            return
        }
        if backing?.key.renderSerial != renderSerial || backing?.key.privacyEpoch != privacyEpoch {
            backing = nil
        }
        if opacity?.key.renderSerial != renderSerial || opacity?.key.privacyEpoch != privacyEpoch {
            opacity = nil
        }
    }

    /// Whether every pixel in `base` has alpha 255, cached per `(renderSerial, privacyEpoch)`.
    public mutating func isOpaque(_ base: CGImage, renderSerial: UInt64, privacyEpoch: UInt64) -> Bool {
        let key = OpacityKey(renderSerial: renderSerial, privacyEpoch: privacyEpoch)
        if let opacity, opacity.key == key { return opacity.isOpaque }
        let result = Self.computeIsOpaque(base)
        opacity = (key, result)
        return result
    }

    /// Returns a display-resolution backing for `base` when downscaling to `targetPixelSize`,
    /// or `base` itself when at or above 1:1 (where nearest-neighbor draws directly without
    /// allocating an upscaled bitmap).
    public mutating func resolvedImage(
        for base: CGImage, renderSerial: UInt64, privacyEpoch: UInt64, targetPixelSize: PixelSize,
        interpolation: CGInterpolationQuality
    ) -> (image: CGImage, interpolation: CGInterpolationQuality) {
        guard targetPixelSize.width > 0, targetPixelSize.height > 0,
            targetPixelSize.width < base.width, targetPixelSize.height < base.height
        else {
            backing = nil
            sync(base: base, renderSerial: renderSerial, privacyEpoch: privacyEpoch)
            return (base, interpolation)
        }
        let key = BackingKey(
            renderSerial: renderSerial, privacyEpoch: privacyEpoch, targetSize: targetPixelSize,
            interpolation: interpolation)
        if let backing, backing.key == key {
            return (backing.image, .low)
        }
        let opaque = isOpaque(base, renderSerial: renderSerial, privacyEpoch: privacyEpoch)
        if let scaled = Self.makeScaledBacking(
            base, targetSize: targetPixelSize, interpolation: interpolation, opaque: opaque)
        {
            backing = (key, scaled)
            return (scaled, .low)
        }
        return (base, interpolation)
    }

    private static func makeScaledBacking(
        _ base: CGImage, targetSize: PixelSize, interpolation: CGInterpolationQuality, opaque: Bool
    ) -> CGImage? {
        guard let space = Self.sRGB else { return nil }
        let alphaInfo: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard
            let context = CGContext(
                data: nil, width: targetSize.width, height: targetSize.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: bitmapInfo)
        else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = interpolation
        context.draw(base, in: CGRect(x: 0, y: 0, width: targetSize.width, height: targetSize.height))
        return context.makeImage()
    }

    private static func computeIsOpaque(_ base: CGImage) -> Bool {
        switch base.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return true
        case .premultipliedLast, .last:
            break
        default:
            return false
        }
        guard base.bitsPerComponent == 8, base.bitsPerPixel == 32 else { return false }
        let order = base.bitmapInfo.intersection(.byteOrderMask)
        guard order == .byteOrder32Big || order == .byteOrderDefault else { return false }
        let width = base.width, height = base.height, bytesPerRow = base.bytesPerRow
        guard width > 0, height > 0, bytesPerRow >= width * 4,
            let data = base.dataProvider?.data,
            CFDataGetLength(data) >= (height - 1) * bytesPerRow + width * 4,
            let bytes = unsafe CFDataGetBytePtr(data)
        else { return false }
        // Invariant: `CFDataGetLength(data) >= (height - 1) * bytesPerRow + width * 4`, so every
        // accessed byte offset in `[0, width * 4)` per row is strictly within `bytes`.
        return withExtendedLifetime(data) {
            let pairs = width / 2
            let hasOddTrailing = (width & 1) != 0
            let alphaMask: UInt64 = 0xFF00_0000_FF00_0000
            let raw = unsafe UnsafeRawPointer(bytes)
            for y in 0..<height {
                let row = unsafe raw.advanced(by: y * bytesPerRow)
                for pair in 0..<pairs {
                    let word = unsafe row.loadUnaligned(fromByteOffset: pair * 8, as: UInt64.self)
                    if (word & alphaMask) != alphaMask { return false }
                }
                if hasOddTrailing, unsafe row.load(fromByteOffset: pairs * 8 + 3, as: UInt8.self) != 255 {
                    return false
                }
            }
            return true
        }
    }
}
