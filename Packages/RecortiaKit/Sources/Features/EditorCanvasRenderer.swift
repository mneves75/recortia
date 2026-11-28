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
        var annotations = document.annotations
        if let draft { annotations.append(draft) }
        context.saveGState()
        do {
            defer { context.restoreGState() }
            context.clip(to: canvas)
            try AnnotationRenderer.draw(annotations, in: context)
        }

        // Output-space coverage over vectors, text, and callouts (a mask over a magnifier's
        // destination hides it), rounded outward like the export.
        drawCallouts(document, base: calloutBase, in: context)
        context.saveGState()
        context.setShouldAntialias(false)
        for mask in document.masks where mask.fill.isOpaque {
            context.setFillColor(mask.fill.cgColor)
            context.fill(EditorGeometry.outwardIntegral(mask.outputRect).cg.intersection(canvas))
        }
        context.restoreGState()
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
