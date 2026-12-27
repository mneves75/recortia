import CoreGraphics
import Domain
import Foundation

/// Errors from compositing a numbered multi-capture stitch image.
public enum StitchRenderError: Error, Equatable, Sendable {
    case layout(StitchLayoutError)
    case renderFailed
    case encodeFailed
}

/// Renders `2...12` decoded images into a single neutral-backed, numbered PNG sheet through
/// `ExportEncoder` so output carries zero metadata chunks (`ExportContainerFilter`).
public enum StitchRenderer {
    private static let canvasFill = RGBA(r: 244, g: 245, b: 247, a: 255)
    private static let cellBorder = RGBA(r: 203, g: 213, b: 225, a: 255)
    private static let badgeFill = RGBA(r: 17, g: 24, b: 39, a: 255)

    public static func renderPNG(images: [CGImage]) throws(StitchRenderError) -> Data {
        try renderPNG(
            sizes: images.map { PixelSize(width: $0.width, height: $0.height) },
            loadImage: { images[$0] })
    }

    /// Two-pass streaming stitch: plans layout from declared sizes, then decodes and draws one
    /// image at a time inside `autoreleasepool` so peak RAM holds only one source raster plus the
    /// composite canvas instead of all up to 12 decoded captures at once.
    public static func renderPNG(
        sizes: [PixelSize], loadImage: (Int) throws(StitchRenderError) -> CGImage
    ) throws(StitchRenderError) -> Data {
        let plan: StitchLayout.Plan
        do throws(StitchLayoutError) {
            plan = try StitchLayout.arrange(sizes: sizes)
        } catch {
            throw .layout(error)
        }
        guard plan.cells.count == sizes.count else { throw .renderFailed }

        var raster: RenderRaster
        var failure: StitchRenderError?
        do {
            raster = try RenderRaster(width: plan.canvasSize.width, height: plan.canvasSize.height)
            raster.fill(raster.bounds, with: Self.canvasFill)
            try raster.withTopLeftContext { (context: CGContext) throws(RenderError) in
                context.interpolationQuality = .high
                for cell in plan.cells {
                    let stepError: StitchRenderError? = autoreleasepool {
                        let image: CGImage
                        do throws(StitchRenderError) {
                            image = try loadImage(cell.index)
                        } catch {
                            return error
                        }
                        guard PixelSize(width: image.width, height: image.height) == sizes[cell.index] else {
                            return .renderFailed
                        }
                        let frame = cell.frame.cg
                        DrawingPrimitives.drawUpright(image, in: frame, context)
                        context.saveGState()
                        context.setStrokeColor(Self.cellBorder.cgColor)
                        context.setLineWidth(1)
                        context.stroke(frame.insetBy(dx: 0.5, dy: 0.5))
                        context.restoreGState()
                        return nil
                    }
                    if let stepError {
                        failure = stepError
                        return
                    }
                }
                for cell in plan.cells {
                    let badge = Annotation(
                        kind: .step(center: Point(x: 0, y: 0), number: cell.index + 1, style: .filled),
                        style: Annotation.Style(
                            stroke: Self.badgeFill, fill: Self.badgeFill, lineWidth: max(3.5, cell.badgeRadius / 4),
                            opacity: 1, contrastOutline: true))
                    context.saveGState()
                    context.translateBy(x: cell.badgeCenter.x, y: cell.badgeCenter.y)
                    // A step has a smallest size, so a smaller badge is that one scaled down.
                    let shrink = min(1, cell.badgeRadius / badge.stepRadius)
                    context.scaleBy(x: shrink, y: shrink)
                    try AnnotationRenderer.draw([badge], in: context)
                    context.restoreGState()
                }
            }
        } catch {
            throw failure ?? .renderFailed
        }
        if let failure { throw failure }

        guard let composed = raster.makeImage(opaque: true) else { throw .renderFailed }
        do throws(ExportError) {
            return try ExportEncoder.encode(composed, options: ExportOptions(format: .png, automaticFormat: false))
        } catch {
            throw .encodeFailed
        }
    }
}
