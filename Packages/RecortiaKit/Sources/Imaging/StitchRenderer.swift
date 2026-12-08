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
        let plan: StitchLayout.Plan
        do throws(StitchLayoutError) {
            plan = try StitchLayout.arrange(sizes: images.map { PixelSize(width: $0.width, height: $0.height) })
        } catch {
            throw .layout(error)
        }
        guard plan.cells.count == images.count else { throw .renderFailed }

        var raster: RenderRaster
        do {
            raster = try RenderRaster(width: plan.canvasSize.width, height: plan.canvasSize.height)
            raster.fill(raster.bounds, with: Self.canvasFill)
            try raster.withTopLeftContext { (context: CGContext) throws(RenderError) in
                context.interpolationQuality = .high
                var badges: [Annotation] = []
                badges.reserveCapacity(plan.cells.count)
                for cell in plan.cells {
                    let image = images[cell.index]
                    let frame = cell.frame.cg
                    DrawingPrimitives.drawUpright(image, in: frame, context)
                    context.saveGState()
                    context.setStrokeColor(Self.cellBorder.cgColor)
                    context.setLineWidth(1)
                    context.stroke(frame.insetBy(dx: 0.5, dy: 0.5))
                    context.restoreGState()
                    let badgeStyle = Annotation.Style(
                        stroke: Self.badgeFill, fill: Self.badgeFill,
                        lineWidth: max(3.5, cell.badgeRadius / 4.0), opacity: 1, contrastOutline: true)
                    badges.append(
                        Annotation(
                            kind: .step(center: cell.badgeCenter, number: cell.index + 1, style: .filled),
                            style: badgeStyle))
                }
                try AnnotationRenderer.draw(badges, in: context)
            }
        } catch {
            throw .renderFailed
        }

        guard let composed = raster.makeImage(opaque: true) else { throw .renderFailed }
        do throws(ExportError) {
            return try ExportEncoder.encode(composed, options: ExportOptions(format: .png, automaticFormat: false))
        } catch {
            throw .encodeFailed
        }
    }
}
