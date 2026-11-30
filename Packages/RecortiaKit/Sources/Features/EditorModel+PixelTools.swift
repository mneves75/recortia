import CoreGraphics
import Domain
import Foundation
import Imaging

// Pixel tools (FR-11, PIX-01): bounded color sampling in sRGB, a nearest-neighbor loupe, and
// a ruler in document pixels. They sample only the sanitized base, and only while it is current,
// so they can never read a pixel a redaction covers. Results do not depend on zoom.
extension EditorModel {
    /// Screen points per document pixel for measurements, only when that is known: a single
    /// captured image shown unscaled and unrotated. Imported images have pixels, not points.
    public var measurementPointScale: Double? {
        let d = session.document
        guard d.layers.count == 1, let layer = d.layers.first, layer.placement.scale == 1,
            layer.placement.rotation == 0, let scale = d.assets[layer.assetID]?.pointPixelScale,
            scale.isFinite, scale > 0
        else { return nil }
        return scale
    }

    func measurement(from start: Point<DocumentSpace>, to end: Point<DocumentSpace>) -> EditorMeasurement {
        EditorMeasurement(start: start, end: end, pointPixelScale: measurementPointScale)
    }

    public func clearRuler() {
        ruler = nil
        edgeRuler = nil
    }

    /// Scans outward from `p` on the current sanitized base raster to the nearest contrast edges (G-04).
    public func measureEdges(at p: Point<DocumentSpace>) {
        guard !isClosed, admitsAction(), let pixel = pixel(at: p) else { return }
        guard isBaseCurrent, let base = baseImage else {
            post(.previewNotReady)
            return
        }
        guard let source = basePixel(x: pixel.x, y: pixel.y, in: base),
            let measured = EdgeRuler.measure(in: base, atX: source.x, y: source.y)
        else { return }
        ruler = nil
        edgeRuler = measured
    }

    /// The document pixel containing `p`, when it lies on the canvas.
    func pixel(at p: Point<DocumentSpace>) -> (x: Int, y: Int)? {
        let canvas = session.document.canvasRect
        guard p.isFinite, canvas.contains(p),
            let x = Int(exactly: p.x.rounded(.down)), let y = Int(exactly: p.y.rounded(.down))
        else { return nil }
        return (x, y)
    }

    /// Samples the current sanitized base at document pixel (x, y).
    func sample(x: Int, y: Int) -> EditorColorSample? {
        guard isBaseCurrent, let base = baseImage else {
            post(.previewNotReady)
            return nil
        }
        guard let pixel = basePixel(x: x, y: y, in: base),
            let color = PixelSampler.color(atX: pixel.x, y: pixel.y, in: base)
        else { return nil }
        return EditorColorSample(x: x, y: y, color: color)
    }

    private func basePixel(x: Int, y: Int, in base: CGImage) -> (x: Int, y: Int)? {
        let canvas = session.document.canvasSize
        guard canvas.width > 0, canvas.height > 0 else { return nil }
        let sx = Double(base.width) / canvas.width, sy = Double(base.height) / canvas.height
        guard let px = Int(exactly: (Double(x) * sx).rounded(.down)),
            let py = Int(exactly: (Double(y) * sy).rounded(.down))
        else { return nil }
        return (px, py)
    }

    public func inspect(at p: Point<DocumentSpace>) {
        guard admitsAction(), let pixel = pixel(at: p) else {
            inspection = nil
            return
        }
        inspection = sample(x: pixel.x, y: pixel.y)
    }

    /// Color picker click: keeps the sampled color for display and explicit copy.
    func pickColor(at p: Point<DocumentSpace>) {
        guard !isClosed, let pixel = pixel(at: p) else { return }
        invalidateColorPick()
        let size = colorSampleSize, darkest = samplesDarkestPixel
        if size == .singlePixel, !darkest {
            pickedColor = sample(x: pixel.x, y: pixel.y)
            return
        }
        guard isBaseCurrent, let base = baseImage else {
            post(.previewNotReady)
            return
        }
        guard let source = basePixel(x: pixel.x, y: pixel.y, in: base) else { return }
        let side = darkestSide(in: base)
        let identity = session.requestIdentity(), key = currentBaseKey, request = UUID()
        colorPickRequest = request
        colorPickTask = Task { [weak self] in
            let color =
                darkest
                ? await PixelSampler.darkestColor(centerX: source.x, y: source.y, in: base, side: side)
                : await PixelSampler.averageColor(atX: source.x, y: source.y, in: base, radius: size.radius)
            guard let self, self.colorPickRequest == request else { return }
            self.colorPickTask = nil
            self.colorPickRequest = nil
            guard !Task.isCancelled, !self.isClosed, self.session.accepts(identity), self.isBaseCurrent,
                self.currentBaseKey == key, self.baseImage === base, self.colorSampleSize == size,
                self.samplesDarkestPixel == darkest, let color
            else { return }
            self.pickedColor = EditorColorSample(x: pixel.x, y: pixel.y, color: color)
        }
    }

    /// The darkest-pixel box side in base pixels: 20 points through the capture's point scale, or
    /// 20 pixels when the document has none (an imported image has pixels, not points).
    func darkestSide(in base: CGImage) -> Int {
        let canvas = session.document.canvasSize
        let basePerDocument = canvas.width > 0 ? Double(base.width) / canvas.width : 1
        let side = (20 * (measurementPointScale ?? 1) * basePerDocument).rounded()
        guard side.isFinite else { return 20 }
        return Int(
            min(max(side, Double(PixelSampler.darkestSides.lowerBound)), Double(PixelSampler.darkestSides.upperBound)))
    }

    /// A different neighborhood requires a new deliberate pick.
    public func setColorSampleSize(_ size: PixelSampleSize) {
        guard !isClosed, admitsAction(), size != colorSampleSize else { return }
        invalidateColorPick()
        storedColorSampleSize = size
    }

    /// Switching between darkest-pixel and area sampling also requires a new pick.
    public func setSamplesDarkestPixel(_ darkest: Bool) {
        guard !isClosed, admitsAction(), darkest != samplesDarkestPixel else { return }
        invalidateColorPick()
        storedSamplesDarkestPixel = darkest
    }

    func invalidateColorPick() {
        colorPickTask?.cancel()
        colorPickTask = nil
        colorPickRequest = nil
        pickedColor = nil
    }

    /// The format Copy uses, a preference shared by every editor (HEX by default).
    public var colorFormat: ColorFormat {
        get { environment.settings.preferences.colorFormat }
        set {
            guard !isClosed, newValue != colorFormat else { return }
            environment.settings.update { $0.colorFormat = newValue }
        }
    }

    /// The picked color as `colorFormat` text, while the sanitized base it came from is current.
    public var pickedColorText: String? {
        guard isBaseCurrent, let picked = pickedColor else { return nil }
        return picked.color.formatted(colorFormat)
    }

    /// Copies the picked color as `colorFormat` plain text (explicit action only).
    @discardableResult
    public func copyPickedColor() -> Bool {
        guard !isClosed, let text = pickedColorText else { return false }
        return copyText(text, success: .colorCopied)
    }

    /// Makes the picked color one side of the contrast pair. Refused for a translucent pick:
    /// WCAG 2 contrast is defined between opaque colors.
    @discardableResult
    public func usePickedColor(as role: ContrastRole) -> Bool {
        guard !isClosed, isBaseCurrent, let color = pickedColor?.color, color.isOpaque else { return false }
        switch role {
        case .text: contrastText = color
        case .background: contrastBackground = color
        }
        return true
    }

    /// WCAG 2 contrast of the chosen text and background colors, once both are set.
    public var contrast: ContrastRatio? {
        guard let contrastText, let contrastBackground else { return nil }
        return ContrastRatio(foreground: contrastText, background: contrastBackground)
    }

    func clearContrastColors() {
        contrastText = nil
        contrastBackground = nil
    }

    /// A crop of up to (2·radius+1) pixels per axis around the inspected pixel, clipped to the
    /// current sanitized base, for drawing without interpolation. Nil when no pixel is inspected
    /// or the base is not current.
    public func loupe(radius: Int = 7) -> EditorLoupe? {
        guard let inspection, isBaseCurrent, let base = baseImage, radius >= 0 else { return nil }
        let canvas = session.document.canvasSize
        guard canvas.width > 0, canvas.height > 0 else { return nil }
        // The base is rendered at scale 1, so base pixels are document pixels.
        guard base.width == Int(exactly: canvas.width.rounded()),
            base.height == Int(exactly: canvas.height.rounded()),
            inspection.x >= 0, inspection.x < base.width, inspection.y >= 0, inspection.y < base.height
        else { return nil }
        let x0 = inspection.x - min(radius, inspection.x), y0 = inspection.y - min(radius, inspection.y)
        let x1 = inspection.x + min(radius, base.width - inspection.x - 1) + 1
        let y1 = inspection.y + min(radius, base.height - inspection.y - 1) + 1
        guard x1 > x0, y1 > y0,
            let image = base.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
        else { return nil }
        return EditorLoupe(image: image, originX: x0, originY: y0, centerX: inspection.x, centerY: inspection.y)
    }
}
