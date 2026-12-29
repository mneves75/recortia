import CoreGraphics
import Darwin
import Domain
import Foundation

/// The synchronous render core. Order (SPEC §8): validate and budget → fill source-bound masks
/// on a copy of each source → crop/transform/resample → cosmetic effects sampled from the
/// sanitized composite → annotations → output-space masks → callouts → output-space masks → presentation → alpha
/// normalization. Nothing downstream of the sanitized copies can see an original source pixel.
enum RenderEngine {
    static func isMainThread() -> Bool { pthread_main_np() != 0 }

    static let maxEffectRadius = 512.0

    // MARK: - Entry points

    /// Each refuses, before it allocates, what its own buffers would take over `limit` bytes.
    static func render(
        _ document: Document, sources: [AssetID: CGImage], scale: Double, limit: Int = RenderLimits.maxWorkingBytes
    ) throws(RenderError) -> CGImage {
        try renderWithOpacity(document, sources: sources, scale: scale, limit: limit).image
    }

    static func renderWithOpacity(
        _ document: Document, sources: [AssetID: CGImage], scale: Double, limit: Int = RenderLimits.maxWorkingBytes
    ) throws(RenderError) -> (image: CGImage, isOpaque: Bool) {
        guard scale.isFinite, scale > 0, document.resizeScale.isFinite, document.resizeScale > 0 else {
            throw RenderError.invalidScale
        }
        let s = scale * document.resizeScale
        guard s.isFinite, s > 0 else { throw RenderError.invalidScale }
        try validate(document, sources: sources)
        let content = document.contentRect
        guard !content.isEmpty else { throw RenderError.invalidGeometry }

        let frame = document.outputFrame(exportScale: scale)
        let size = frame.pixelSize
        let map = CGAffineTransform(
            a: s, b: 0, c: 0, d: s, tx: frame.contentOriginX - content.minX * s,
            ty: frame.contentOriginY - content.minY * s)
        var framing = document.presentation
        framing.border = nil
        framing.watermark = nil
        // Without an aspect ratio there is no spare room for these to place the content in.
        if framing.aspect == .free { (framing.balancesContent, framing.alignment) = (true, .center) }
        let presented = !framing.isPlain
        try checkBudget(
            document, sources: sources, outputSize: size, map: map, presented: presented, drawsCallouts: true,
            watermarkOpacityLayer: (document.presentation.watermark?.opacity ?? 1) < 1, limit: limit)

        var raster = try RenderRaster(width: size.width, height: size.height)
        let contentPixels = content.cg.applying(map)
        guard let contentBounds = PixelRect.outward(contentPixels, within: raster.bounds) else {
            throw RenderError.invalidGeometry
        }
        let usedDirect = try composeDirectSingleLayer(
            into: &raster, document, sources: sources, map: map, content: content, pixelClip: contentBounds)
        var images: [CGImage]?
        if !usedDirect {
            let layerImages = try sanitizedLayerImages(document, sources: sources, presented: presented)
            images = layerImages
            try composeBase(
                into: &raster, document, images: layerImages, map: map, clip: content, pixelClip: contentBounds)
        }
        try raster.withTopLeftContext { (context: CGContext) throws(RenderError) in
            context.concatenate(map)
            context.clip(to: content.cg)
            try AnnotationRenderer.draw(document.annotations, in: context)
        }
        applyOutputMasks(&raster, document, map: map, pixelClip: contentBounds)
        if let layerImages = images {
            try drawCallouts(
                &raster, document, images: layerImages, map: map, content: content, pixelClip: contentBounds)
            images = nil
            // Secure masks are the topmost layer: a mask drawn over a callout (a magnifier's
            // destination) must hide what the callout draws there.
            applyOutputMasks(&raster, document, map: map, pixelClip: contentBounds)
        }

        let backgroundImage: CGImage? =
            if case .image(let assetID) = framing.background { sources[assetID] } else { nil }
        // Balance moves the finished, sanitized content as a whole, so it cannot uncover anything.
        let shift = document.presentation.centresOpaqueContent ? balanceShift(raster, content: contentBounds) : (0, 0)
        var final =
            presented
            ? try present(
                &raster, framing, contentRect: contentPixels, scale: s, shift: shift,
                backgroundImage: backgroundImage)
            : raster
        try decorate(&final, with: document.presentation, scale: s)
        let isOpaque = final.normalizeTransparentPixels()
        guard let image = final.makeImage() else { throw RenderError.allocationFailed }
        return (image, isOpaque)
    }

    static func renderBase(
        _ document: Document, sources: [AssetID: CGImage], scale: Double, limit: Int = RenderLimits.maxWorkingBytes
    ) throws(RenderError) -> CGImage {
        guard scale.isFinite, scale > 0 else { throw RenderError.invalidScale }
        try validate(document, sources: sources, presented: false)
        let w = (document.canvasSize.width * scale).rounded(), h = (document.canvasSize.height * scale).rounded()
        guard w.isFinite, h.isFinite, w < Double(Int32.max), h < Double(Int32.max) else {
            throw RenderError.budgetExceeded(estimatedBytes: Int.max, limit: limit)
        }
        let size = PixelSize(width: max(1, Int(w)), height: max(1, Int(h)))
        let map = CGAffineTransform(scaleX: scale, y: scale)
        try checkBudget(
            document, sources: sources, outputSize: size, map: map, presented: false, drawsCallouts: false,
            limit: limit)

        if let fast = try fastSingleIdentityRenderBase(document, sources: sources, size: size, scale: scale, map: map) {
            return fast
        }

        let images = try sanitizedLayerImages(document, sources: sources, presented: false)
        var raster = try RenderRaster(width: size.width, height: size.height)
        try composeBase(
            into: &raster, document, images: images, map: map, clip: document.canvasRect, pixelClip: raster.bounds)
        applyOutputMasks(&raster, document, map: map, pixelClip: raster.bounds)
        raster.normalizeTransparentPixels()
        guard let image = raster.makeImage() else { throw RenderError.allocationFailed }
        return image
    }

    /// Fast path for 1:1 uncropped single-layer `renderBase` without cosmetic effects:
    /// avoids allocating redundant full-canvas rasters while preserving exact RED-01/RED-02 output.
    private static func fastSingleIdentityRenderBase(
        _ document: Document, sources: [AssetID: CGImage], size: PixelSize, scale: Double, map: CGAffineTransform
    ) throws(RenderError) -> CGImage? {
        guard scale == 1, document.obfuscations.isEmpty, document.layers.count == 1,
            let layer = document.layers.first,
            layer.opacity == 1, layer.placement == LayerPlacement(),
            let raw = sources[layer.assetID],
            raw.width == size.width, raw.height == size.height,
            document.canvasSize.width >= Double(size.width),
            document.canvasSize.height >= Double(size.height)
        else { return nil }
        let full = PixelRect(x: 0, y: 0, width: raw.width, height: raw.height)
        guard layer.sourceCrop == nil || layer.sourceCrop == full else { return nil }
        if document.masks.isEmpty {
            return RenderRaster.isNormalizedCanonical(raw) ? raw : nil
        }
        // Single raster copy with source-bound + under-layer + output-space masks applied in place.
        let underMasks: [(fill: RGBA, regions: [AssetID: [PixelRect]])]
        do {
            underMasks = try document.masks.map { ($0.fill, try document.sourceRegions(for: $0.outputRect)) }
        } catch {
            throw RenderError.invalidGeometry
        }
        if Task.isCancelled { throw RenderError.canceled }
        var raster = try RenderRaster(image: raw)
        for mask in document.masks {
            for region in mask.sourceRegions[layer.assetID] ?? [] { raster.fill(region, with: mask.fill) }
        }
        for mask in underMasks {
            for region in mask.regions[layer.assetID] ?? [] { raster.fill(region, with: mask.fill) }
        }
        applyOutputMasks(&raster, document, map: map, pixelClip: raster.bounds)
        raster.normalizeTransparentPixels()
        guard let image = raster.makeImage() else { throw RenderError.allocationFailed }
        return image
    }

    // MARK: - Validation and budget

    private static func isFinite(_ rect: Rect<DocumentSpace>) -> Bool {
        rect.origin.isFinite && rect.size.width.isFinite && rect.size.height.isFinite && rect.width >= 0
            && rect.height >= 0
    }

    private static func isSafe(_ rect: PixelRect) -> Bool {
        rect.width >= 0 && rect.height >= 0 && !rect.x.addingReportingOverflow(rect.width).overflow
            && !rect.y.addingReportingOverflow(rect.height).overflow
    }

    static func validate(_ document: Document, sources: [AssetID: CGImage], presented: Bool = true) throws(RenderError)
    {
        let canvas = document.canvasSize
        guard canvas.width.isFinite, canvas.height.isFinite, canvas.width > 0, canvas.height > 0 else {
            throw RenderError.invalidGeometry
        }
        try validateBackground(document, sources: sources, presented: presented)
        guard document.presentation.placement.isValid else { throw RenderError.invalidGeometry }
        try validateLayers(document, sources: sources)
        try validateMasksAndObfuscations(document)
        guard document.annotations.allSatisfy(AnnotationRenderer.isDrawable) else { throw RenderError.invalidGeometry }
        if let crop = document.crop, !isFinite(crop) { throw RenderError.invalidGeometry }
        try validatePresentation(document.presentation)
        try validateCallouts(document.callouts)
    }

    private static func validateBackground(
        _ document: Document, sources: [AssetID: CGImage], presented: Bool
    ) throws(RenderError) {
        guard presented, case .image(let assetID) = document.presentation.background else { return }
        guard let bgAsset = document.assets[assetID], let bgImage = sources[assetID] else {
            throw RenderError.missingPixels
        }
        guard bgImage.width == bgAsset.pixelSize.width, bgImage.height == bgAsset.pixelSize.height else {
            throw RenderError.invalidGeometry
        }
        // Defense-in-depth RED-01: never render a masked source asset directly as an unmasked background.
        if document.masks.contains(where: { $0.sourceRegions[assetID] != nil }) {
            throw RenderError.invalidGeometry
        }
    }

    private static func validateLayers(_ document: Document, sources: [AssetID: CGImage]) throws(RenderError) {
        for layer in document.layers {
            guard let asset = document.assets[layer.assetID] else { throw RenderError.unknownAsset }
            guard let image = sources[layer.assetID] else { throw RenderError.missingPixels }
            guard image.width == asset.pixelSize.width, image.height == asset.pixelSize.height else {
                throw RenderError.invalidGeometry
            }
            let placement = layer.placement
            guard placement.translation.isFinite, placement.scale.isFinite, placement.scale > 0,
                placement.rotation.isFinite, layer.opacity.isFinite, (0...1).contains(layer.opacity)
            else { throw RenderError.invalidGeometry }
            if let crop = layer.sourceCrop {
                guard isSafe(crop), !crop.isEmpty, crop.x >= 0, crop.y >= 0, crop.maxX <= asset.pixelSize.width,
                    crop.maxY <= asset.pixelSize.height
                else { throw RenderError.invalidGeometry }
            }
        }
    }

    private static func validateMasksAndObfuscations(_ document: Document) throws(RenderError) {
        for mask in document.masks {
            guard mask.fill.isOpaque else { throw RenderError.translucentSecureMask }
            guard isFinite(mask.outputRect), mask.sourceRegions.values.allSatisfy({ $0.allSatisfy(isSafe) }) else {
                throw RenderError.invalidGeometry
            }
        }
        for obfuscation in document.obfuscations {
            let amount: Double
            switch obfuscation.style {
            case .blur(let radius): amount = radius
            case .pixelate(let blockSize): amount = blockSize
            case .erase: amount = 1
            }
            guard isFinite(obfuscation.rect), amount.isFinite, amount > 0 else { throw RenderError.invalidGeometry }
        }
    }

    private static func validatePresentation(_ presentation: Presentation) throws(RenderError) {
        guard presentation.padding.isFinite, presentation.padding >= 0, presentation.cornerRadius.isFinite,
            presentation.cornerRadius >= 0, presentation.border?.isValid != false,
            presentation.watermark?.isValid != false, presentation.inset?.isValid != false
        else { throw RenderError.invalidGeometry }
        if let shadow = presentation.shadow {
            guard shadow.radius.isFinite, shadow.radius >= 0, shadow.offsetY.isFinite, shadow.opacity.isFinite else {
                throw RenderError.invalidGeometry
            }
        }
        if case .linearGradient(_, _, let angle) = presentation.background, !angle.isFinite {
            throw RenderError.invalidGeometry
        }
    }

    private static func validateCallouts(_ callouts: [Callout]) throws(RenderError) {
        for callout in callouts {
            switch callout.kind {
            case .spotlight(let rect, let dim):
                guard isFinite(rect), dim.isFinite else { throw RenderError.invalidGeometry }
            case .magnifier(let source, let destination):
                guard isFinite(source), isFinite(destination), !source.isEmpty, !destination.isEmpty else {
                    throw RenderError.invalidGeometry
                }
            }
        }
    }

    /// Estimates the renderer's own buffers and refuses before allocating any of them.
    static func checkBudget(
        _ document: Document, sources: [AssetID: CGImage], outputSize: PixelSize, map: CGAffineTransform,
        presented: Bool, drawsCallouts: Bool, watermarkOpacityLayer: Bool = false,
        limit: Int = RenderLimits.maxWorkingBytes
    ) throws(RenderError) {
        var pixels = 0
        var overflow = false
        func add(_ value: Int) {
            let (sum, didOverflow) = pixels.addingReportingOverflow(value)
            pixels = sum
            overflow = overflow || didOverflow
        }
        guard !outputSize.isEmpty, let outputArea = outputSize.checkedArea,
            outputSize.width <= RenderLimits.maxOutputSide, outputSize.height <= RenderLimits.maxOutputSide,
            outputArea <= RenderLimits.maxOutputPixels
        else {
            let area = outputSize.checkedArea ?? Int.max
            let (bytes, didOverflow) = area.multipliedReportingOverflow(by: 4)
            throw RenderError.budgetExceeded(
                estimatedBytes: didOverflow ? Int.max : max(bytes, limit + 1), limit: limit)
        }
        add(outputArea)
        if presented { add(outputArea) }
        if watermarkOpacityLayer { add(outputArea) }
        var seen = Set<AssetID>()
        // `RenderRaster.fill` writes from one temporary row, at most as wide as the widest raster.
        var fillRow = outputSize.width
        if presented, case .image(let assetID) = document.presentation.background {
            guard document.assets[assetID] != nil, let bgImage = sources[assetID] else {
                throw RenderError.missingPixels
            }
            if seen.insert(assetID).inserted {
                add(bgImage.width * bgImage.height)
                fillRow = max(fillRow, bgImage.width)
            }
        }
        guard document.presentation.placement.isValid else { throw RenderError.invalidGeometry }
        for layer in document.layers {
            if seen.insert(layer.assetID).inserted, let image = sources[layer.assetID] {
                add(image.width * image.height)
                fillRow = max(fillRow, image.width)
            }
            if let crop = layer.sourceCrop { add(crop.width * crop.height) }
        }
        add(fillRow)
        let outputBounds = PixelRect(x: 0, y: 0, width: outputSize.width, height: outputSize.height)
        var scratch = maxEffectScratch(for: document.obfuscations, in: outputBounds, transform: map)
        if drawsCallouts {
            for callout in document.callouts {
                scratch = max(
                    scratch,
                    maxCalloutScratch(callout, obfuscations: document.obfuscations, in: outputBounds, transform: map))
            }
        }
        add(scratch)
        let (bytes, bytesOverflow) = pixels.multipliedReportingOverflow(by: 4)
        guard !overflow, !bytesOverflow, bytes <= limit else {
            throw RenderError.budgetExceeded(estimatedBytes: overflow || bytesOverflow ? Int.max : bytes, limit: limit)
        }
    }

    private static func maxEffectScratch(
        for obfuscations: [CosmeticObfuscation], in bounds: PixelRect, transform: CGAffineTransform
    ) -> Int {
        let scaleFactor = abs(transform.a * transform.d - transform.b * transform.c).squareRoot()
        var peak = 0
        for obfuscation in obfuscations {
            guard let area = PixelRect.outward(obfuscation.rect.cg.applying(transform), within: bounds) else {
                continue
            }
            switch obfuscation.style {
            case .blur(let radius):
                let radii = RenderEffects.boxRadii(sigma: min(radius * scaleFactor, maxEffectRadius))
                let margin = radii.reduce(0, +)
                let regionWidth = min(bounds.width, area.width + 2 * margin)
                let regionHeight = min(bounds.height, area.height + 2 * margin)
                peak = max(
                    peak,
                    RenderEffects.blurScratchPixels(regionWidth: regionWidth, regionHeight: regionHeight, radii: radii))
            case .pixelate:
                peak = max(peak, area.width * area.height)
            case .erase:
                let ringPixels = (area.width + 2) * (area.height + 2)
                peak = max(peak, ringPixels + area.width * area.height)
            }
        }
        return peak
    }

    private static func maxCalloutScratch(
        _ callout: Callout, obfuscations: [CosmeticObfuscation], in outputBounds: PixelRect,
        transform map: CGAffineTransform
    ) -> Int {
        guard case .magnifier(let source, let destination) = callout.kind,
            let area = PixelRect.outward(destination.cg.applying(map), within: outputBounds)
        else { return 0 }
        let areaPixels = area.width * area.height
        let magnifiedBounds = PixelRect(x: 0, y: 0, width: area.width, height: area.height)
        let magnify = CGAffineTransform(translationX: -source.minX, y: -source.minY)
            .concatenating(
                CGAffineTransform(scaleX: destination.width / source.width, y: destination.height / source.height)
            )
            .concatenating(CGAffineTransform(translationX: destination.minX, y: destination.minY))
        let magnifiedMap = magnify.concatenating(map)
            .concatenating(CGAffineTransform(translationX: -Double(area.x), y: -Double(area.y)))
        let effectScratch = maxEffectScratch(for: obfuscations, in: magnifiedBounds, transform: magnifiedMap)
        let (magnifierTotal, didOverflow) = areaPixels.addingReportingOverflow(effectScratch)
        return didOverflow ? Int.max : magnifierTotal
    }

    // MARK: - Stages

    /// One image per layer: a copy of the source with every source-bound mask filled opaquely,
    /// then cropped. Masks bound to an asset apply to every layer that references it (FR-06).
    static func sanitizedLayerImages(
        _ document: Document, sources: [AssetID: CGImage], presented: Bool = true
    ) throws(RenderError) -> [CGImage] {
        var perAsset: [AssetID: CGImage] = [:]
        var result: [CGImage] = []
        let underMasks = try resolveUnderMasks(for: document)
        if presented, case .image(let assetID) = document.presentation.background {
            guard document.assets[assetID] != nil, sources[assetID] != nil else {
                throw RenderError.missingPixels
            }
        }
        guard document.presentation.placement.isValid else { throw RenderError.invalidGeometry }
        for layer in document.layers {
            if Task.isCancelled { throw RenderError.canceled }
            let sanitized = try sanitizedAssetImage(
                layer.assetID, document: document, sources: sources, underMasks: underMasks, cache: &perAsset)
            let full = PixelRect(x: 0, y: 0, width: sanitized.width, height: sanitized.height)
            guard let crop = layer.sourceCrop, crop != full else {
                result.append(sanitized)
                continue
            }
            result.append(try cropLayerImage(sanitized, to: crop))
        }
        return result
    }

    /// A mask also covers, in source pixels, whatever layer lies under its output rectangle now
    /// (a layer added or moved there after the mask was drawn has no stored source regions), so
    /// those pixels are filled before any resampling can blend them into the mask's edge.
    private static func resolveUnderMasks(
        for document: Document
    ) throws(RenderError) -> [(fill: RGBA, regions: [AssetID: [PixelRect]])] {
        guard !document.masks.isEmpty else { return [] }
        do {
            return try document.masks.map { ($0.fill, try document.sourceRegions(for: $0.outputRect)) }
        } catch {
            throw RenderError.invalidGeometry
        }
    }

    private static func sanitizedAssetImage(
        _ assetID: AssetID, document: Document, sources: [AssetID: CGImage],
        underMasks: [(fill: RGBA, regions: [AssetID: [PixelRect]])], cache: inout [AssetID: CGImage]
    ) throws(RenderError) -> CGImage {
        if let cached = cache[assetID] { return cached }
        guard let raw = sources[assetID] else { throw RenderError.missingPixels }
        if document.masks.isEmpty {
            cache[assetID] = raw
            return raw
        }
        var raster = try RenderRaster(image: raw)
        for mask in document.masks {
            for region in mask.sourceRegions[assetID] ?? [] { raster.fill(region, with: mask.fill) }
        }
        for mask in underMasks {
            for region in mask.regions[assetID] ?? [] { raster.fill(region, with: mask.fill) }
        }
        guard let image = raster.makeImage() else { throw RenderError.allocationFailed }
        cache[assetID] = image
        return image
    }

    /// A real copy, so resampling at the crop edge cannot read pixels outside the crop.
    private static func cropLayerImage(_ sanitized: CGImage, to crop: PixelRect) throws(RenderError) -> CGImage {
        var cropped = try RenderRaster(width: crop.width, height: crop.height)
        try cropped.withTopLeftContext { context in
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            DrawingPrimitives.drawUpright(
                sanitized,
                in: CGRect(x: -crop.x, y: -crop.y, width: sanitized.width, height: sanitized.height), context)
        }
        guard let image = cropped.makeImage() else { throw RenderError.allocationFailed }
        return image
    }

    /// Sanitized layers, then cosmetic effects sampled from that composite.
    static func composeBase(
        into raster: inout RenderRaster, _ document: Document, images: [CGImage], map: CGAffineTransform,
        clip: Rect<DocumentSpace>, pixelClip: PixelRect
    ) throws(RenderError) {
        for (index, (layer, image)) in zip(document.layers, images).enumerated() {
            if Task.isCancelled { throw RenderError.canceled }
            guard let asset = document.assets[layer.assetID] else { throw RenderError.unknownAsset }
            let visible = layer.visibleSourceRect(assetSize: asset.pixelSize)
            let imageToDocument = AffineMap<SourcePixelSpace, SourcePixelSpace>
                .translation(dx: Double(visible.x), dy: Double(visible.y))
                .then(layer.sourceToDocument(assetSize: asset.pixelSize))
            let totalTransform = imageToDocument.cg.concatenating(map)
            if index == 0, layer.opacity == 1, totalTransform.b == 0, totalTransform.c == 0,
                totalTransform.a == 1, totalTransform.d == 1,
                totalTransform.tx.isFinite, totalTransform.ty.isFinite,
                totalTransform.tx == totalTransform.tx.rounded(), totalTransform.ty == totalTransform.ty.rounded(),
                image.width <= raster.width, image.height <= raster.height,
                totalTransform.tx >= 0, totalTransform.ty >= 0,
                totalTransform.tx <= CGFloat(raster.width - image.width),
                totalTransform.ty <= CGFloat(raster.height - image.height)
            {
                let dx = Int(totalTransform.tx)
                let dy = Int(totalTransform.ty)
                let targetRect = CGRect(x: dx, y: dy, width: image.width, height: image.height)
                if dx >= 0, dy >= 0, dx + image.width <= raster.width, dy + image.height <= raster.height,
                    clip.cg.applying(map).contains(targetRect),
                    raster.copyCanonicalPixels(from: image, toOffsetX: dx, y: dy)
                {
                    continue
                }
            }
            try raster.withTopLeftContext { context in
                context.concatenate(map)
                context.clip(to: clip.cg)
                context.concatenate(imageToDocument.cg)
                context.setAlpha(layer.opacity)
                context.interpolationQuality = .high
                DrawingPrimitives.drawUpright(
                    image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height), context)
            }
        }
        applyEffects(&raster, document, map: map, pixelClip: pixelClip)
    }

    /// Direct single-layer 1:1 path when no callouts exist: copies canonical pixels into `raster`
    /// and applies source-bound + under-layer masks in place before output masks and effects,
    /// avoiding a duplicate full-frame copy in `sanitizedLayerImages`.
    private static func composeDirectSingleLayer(
        into raster: inout RenderRaster, _ document: Document, sources: [AssetID: CGImage],
        map: CGAffineTransform, content: Rect<DocumentSpace>, pixelClip: PixelRect
    ) throws(RenderError) -> Bool {
        guard document.callouts.isEmpty, document.layers.count == 1,
            let layer = document.layers.first,
            layer.opacity == 1, layer.placement == LayerPlacement(), layer.sourceCrop == nil,
            let raw = sources[layer.assetID],
            let asset = document.assets[layer.assetID],
            Double(raw.width) == document.canvasSize.width,
            Double(raw.height) == document.canvasSize.height
        else { return false }
        if Task.isCancelled { throw RenderError.canceled }
        let visible = layer.visibleSourceRect(assetSize: asset.pixelSize)
        let imageToDocument = AffineMap<SourcePixelSpace, SourcePixelSpace>
            .translation(dx: Double(visible.x), dy: Double(visible.y))
            .then(layer.sourceToDocument(assetSize: asset.pixelSize))
        let totalTransform = imageToDocument.cg.concatenating(map)
        guard totalTransform.b == 0, totalTransform.c == 0, totalTransform.a == 1, totalTransform.d == 1,
            totalTransform.tx.isFinite, totalTransform.ty.isFinite,
            totalTransform.tx == totalTransform.tx.rounded(), totalTransform.ty == totalTransform.ty.rounded(),
            raw.width <= raster.width, raw.height <= raster.height,
            totalTransform.tx >= 0, totalTransform.ty >= 0,
            totalTransform.tx <= CGFloat(raster.width - raw.width),
            totalTransform.ty <= CGFloat(raster.height - raw.height)
        else { return false }
        let dx = Int(totalTransform.tx)
        let dy = Int(totalTransform.ty)
        let targetRect = CGRect(x: dx, y: dy, width: raw.width, height: raw.height)
        guard dx >= 0, dy >= 0, dx + raw.width <= raster.width, dy + raw.height <= raster.height,
            content.cg.applying(map).contains(targetRect)
        else { return false }
        // Compute under-layer mask regions before copying so geometry errors throw cleanly.
        let underMasks: [(fill: RGBA, regions: [AssetID: [PixelRect]])]
        if document.masks.isEmpty {
            underMasks = []
        } else {
            do {
                underMasks = try document.masks.map { ($0.fill, try document.sourceRegions(for: $0.outputRect)) }
            } catch {
                throw RenderError.invalidGeometry
            }
        }
        guard raster.copyCanonicalPixels(from: raw, toOffsetX: dx, y: dy) else { return false }
        let rawBounds = PixelRect(x: 0, y: 0, width: raw.width, height: raw.height)
        for mask in document.masks {
            for region in mask.sourceRegions[layer.assetID] ?? [] {
                if let clipped = region.clipped(to: rawBounds) {
                    raster.fill(
                        PixelRect(
                            x: clipped.x + dx, y: clipped.y + dy, width: clipped.width, height: clipped.height),
                        with: mask.fill)
                }
            }
        }
        for mask in underMasks {
            for region in mask.regions[layer.assetID] ?? [] {
                if let clipped = region.clipped(to: rawBounds) {
                    raster.fill(
                        PixelRect(
                            x: clipped.x + dx, y: clipped.y + dy, width: clipped.width, height: clipped.height),
                        with: mask.fill)
                }
            }
        }
        applyEffects(&raster, document, map: map, pixelClip: pixelClip)
        return true
    }

    private static func applyEffects(
        _ raster: inout RenderRaster, _ document: Document, map: CGAffineTransform, pixelClip: PixelRect
    ) {
        // Output-space coverage before any neighborhood effect: a layer added or moved under an
        // existing mask has no source-bound region for it, and blur/pixelate must never sample the
        // pixels that mask hides (FR-06). Masks are filled again after annotations.
        applyOutputMasks(&raster, document, map: map, pixelClip: pixelClip)
        let factor = abs(map.a * map.d - map.b * map.c).squareRoot()
        for obfuscation in document.obfuscations {
            guard let area = PixelRect.outward(obfuscation.rect.cg.applying(map), within: pixelClip) else { continue }
            switch obfuscation.style {
            case .blur(let radius):
                RenderEffects.blur(
                    &raster, rect: area, within: pixelClip, radius: min(radius * factor, maxEffectRadius))
            case .pixelate(let blockSize):
                let block = min((blockSize * factor).rounded(), Double(RenderLimits.maxOutputSide))
                RenderEffects.pixelate(&raster, rect: area, blockSize: max(1, Int(block)))
            case .erase:
                RenderEffects.erase(&raster, rect: area, within: pixelClip)
            }
        }
    }

    /// Opaque output-space coverage, rounded outward in output pixels, for vectors and text.
    static func applyOutputMasks(
        _ raster: inout RenderRaster, _ document: Document, map: CGAffineTransform, pixelClip: PixelRect
    ) {
        for mask in document.masks {
            guard let area = PixelRect.outward(mask.outputRect.cg.applying(map), within: pixelClip) else { continue }
            raster.fill(area, with: mask.fill)
        }
    }

    static func drawCallouts(
        _ raster: inout RenderRaster, _ document: Document, images: [CGImage], map: CGAffineTransform,
        content: Rect<DocumentSpace>, pixelClip: PixelRect
    ) throws(RenderError) {
        for callout in document.callouts {
            if Task.isCancelled { throw RenderError.canceled }
            switch callout.kind {
            case .spotlight(let rect, let dimOpacity):
                let alpha = min(max(dimOpacity, 0), 1)
                try raster.withTopLeftContext { context in
                    context.concatenate(map)
                    context.clip(to: content.cg)
                    context.addRect(content.cg)
                    context.addRect(rect.cg)
                    context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha))
                    context.fillPath(using: .evenOdd)
                }
            case .magnifier(let source, let destination):
                try drawMagnifier(
                    &raster, document, images: images, map: map, source: source, destination: destination,
                    content: content, pixelClip: pixelClip)
            }
        }
    }

    /// A magnifier re-renders the sanitized base (layers, effects, masks) through a magnifying
    /// transform. It never reads the output raster, so it cannot show annotations, other
    /// callouts, or itself, and cannot form a render cycle.
    private static func drawMagnifier(
        _ raster: inout RenderRaster, _ document: Document, images: [CGImage], map: CGAffineTransform,
        source: Rect<DocumentSpace>, destination: Rect<DocumentSpace>, content: Rect<DocumentSpace>,
        pixelClip: PixelRect
    ) throws(RenderError) {
        let destinationPixels = destination.cg.applying(map)
        guard let area = PixelRect.outward(destinationPixels, within: pixelClip) else { return }
        var magnified = try RenderRaster(width: area.width, height: area.height)
        let magnify = CGAffineTransform(translationX: -source.minX, y: -source.minY)
            .concatenating(
                CGAffineTransform(scaleX: destination.width / source.width, y: destination.height / source.height)
            )
            .concatenating(CGAffineTransform(translationX: destination.minX, y: destination.minY))
        let magnifiedMap = magnify.concatenating(map)
            .concatenating(CGAffineTransform(translationX: -Double(area.x), y: -Double(area.y)))
        try composeBase(
            into: &magnified, document, images: images, map: magnifiedMap, clip: content,
            pixelClip: magnified.bounds)
        applyOutputMasks(&magnified, document, map: magnifiedMap, pixelClip: magnified.bounds)
        guard let image = magnified.makeImage() else { throw RenderError.allocationFailed }

        let contentPixels = content.cg.applying(map)
        try raster.withTopLeftContext { context in
            context.clip(to: destinationPixels.intersection(contentPixels))
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            DrawingPrimitives.drawUpright(
                image, in: CGRect(x: area.x, y: area.y, width: area.width, height: area.height), context)
        }
        try raster.withTopLeftContext { context in
            context.concatenate(map)
            context.clip(to: content.cg)
            context.setStrokeColor(CGColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 0.9))
            context.setLineWidth(1)
            context.stroke(destination.cg)
        }
    }

    /// The whole-pixel move that centres the content's fully opaque pixels in the output instead of
    /// its box (FR-13 balance), limited so the content box stays inside the output. A window
    /// capture's translucent shadow margin is not opaque, so the window itself ends up centred.
    /// Content with no opaque pixel does not move.
    static func balanceShift(_ raster: RenderRaster, content: PixelRect) -> (dx: Int, dy: Int) {
        guard let opaque = raster.opaqueBounds(in: content) else { return (0, 0) }
        let dx = (raster.width - opaque.width) / 2 - opaque.x
        let dy = (raster.height - opaque.height) / 2 - opaque.y
        return (
            min(max(dx, -content.x), raster.width - content.maxX),
            min(max(dy, -content.y), raster.height - content.maxY)
        )
    }

    /// Samples the average opaque perimeter color of `content` inside `rect` (sanitized
    /// raster only, never raw source pixels) for automatic Framing Inset color matching (G-08).
    private static func perimeterColor(ofBytes bytes: UnsafePointer<UInt8>, width: Int, height: Int, in rect: PixelRect)
        -> RGBA
    {
        let bounds = PixelRect(x: 0, y: 0, width: width, height: height)
        guard let clipped = rect.clipped(to: bounds), !clipped.isEmpty else { return .white }
        var rSum = 0, gSum = 0, bSum = 0, count = 0
        func accum(_ x: Int, _ y: Int) {
            let i = (y * width + x) * 4
            guard unsafe bytes[i + 3] == 255 else { return }
            rSum += Int(unsafe bytes[i])
            gSum += Int(unsafe bytes[i + 1])
            bSum += Int(unsafe bytes[i + 2])
            count += 1
        }
        let stepX = max(1, clipped.width / 64)
        let stepY = max(1, clipped.height / 64)
        var x = clipped.x
        while x < clipped.maxX {
            accum(x, clipped.y)
            if clipped.height > 1 { accum(x, clipped.maxY - 1) }
            x += stepX
        }
        var y = clipped.y + stepY
        while y < clipped.maxY - 1 {
            accum(clipped.x, y)
            if clipped.width > 1 { accum(clipped.maxX - 1, y) }
            y += stepY
        }
        guard count > 0 else { return .white }
        return RGBA(
            r: UInt8((rSum + count / 2) / count),
            g: UInt8((gSum + count / 2) / count),
            b: UInt8((bSum + count / 2) / count),
            a: 255)
    }

    /// Background, card shadow, optional inner mat inset, and the content clipped to a rounded
    /// card, the content moved by `shift` whole pixels.
    static func present(
        _ content: inout RenderRaster, _ presentation: Presentation, contentRect unshifted: CGRect, scale: Double,
        shift: (dx: Int, dy: Int) = (0, 0), backgroundImage: CGImage? = nil
    ) throws(RenderError) -> RenderRaster {
        guard let contentImage = content.makeImage() else { throw RenderError.allocationFailed }
        let bounds = content.bounds
        let width = content.width
        let height = content.height
        // Release `content`'s extra reference before allocating `output`; `contentImage` retains the backing bytes.
        content = try RenderRaster(width: 1, height: 1)
        let opaqueSolid: RGBA? =
            if case .solid(let color) = presentation.background, color.a == 255 { color } else { nil }
        var output: RenderRaster
        if let solid = opaqueSolid {
            output = try RenderRaster(uninitializedWidth: width, height: height)
            // Deterministic full-buffer memset_pattern4 guarantees every byte is initialized.
            output.fill(output.bounds, with: solid)
        } else {
            output = try RenderRaster(width: width, height: height)
        }
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        let placement = presentation.placement
        let baseContentRect = unshifted.offsetBy(dx: CGFloat(shift.dx), dy: CGFloat(shift.dy))
        let contentRect: CGRect
        let drawFullRect: CGRect
        if placement.isCentered {
            contentRect = baseContentRect
            drawFullRect = full.offsetBy(dx: CGFloat(shift.dx), dy: CGFloat(shift.dy))
        } else {
            let pScale = CGFloat(placement.scale)
            let dx = CGFloat(placement.offsetX) * baseContentRect.width
            let dy = CGFloat(placement.offsetY) * baseContentRect.height
            let cx = baseContentRect.midX + dx
            let cy = baseContentRect.midY + dy
            let newW = baseContentRect.width * pScale
            let newH = baseContentRect.height * pScale
            contentRect = CGRect(x: cx - newW / 2, y: cy - newH / 2, width: newW, height: newH)
            drawFullRect = CGRect(
                x: contentRect.minX - baseContentRect.minX * pScale,
                y: contentRect.minY - baseContentRect.minY * pScale,
                width: full.width * pScale,
                height: full.height * pScale)
        }
        let insetPx = CGFloat(presentation.effectiveInsetWidth * scale * placement.scale)
        let cardRect =
            insetPx > 0
            ? (placement.isCentered
                ? contentRect.insetBy(dx: -insetPx, dy: -insetPx).intersection(full)
                : contentRect.insetBy(dx: -insetPx, dy: -insetPx))
            : contentRect
        let radius = min(presentation.cornerRadius * scale, min(cardRect.width, cardRect.height) / 2)
        let card = CGMutablePath()
        card.addRoundedRect(in: cardRect, cornerWidth: radius, cornerHeight: radius)
        let insetFill: RGBA? =
            if insetPx > 0, let inset = presentation.inset {
                if let color = inset.color {
                    color
                } else if let rect = PixelRect.outward(unshifted, within: bounds),
                    let cfData = contentImage.dataProvider?.data,
                    let ptr = unsafe CFDataGetBytePtr(cfData)
                {
                    withExtendedLifetime(cfData) {
                        unsafe perimeterColor(ofBytes: ptr, width: width, height: height, in: rect)
                    }
                } else {
                    .white
                }
            } else {
                nil
            }
        let cornerBoxes: [PixelRect]
        let interiorMask: CGPath?
        if let shadow = presentation.shadow, shadow.opacity > 0, radius > 0,
            cardRect.minX >= 0, cardRect.minY >= 0, cardRect.maxX <= CGFloat(width), cardRect.maxY <= CGFloat(height),
            cardRect.minX == cardRect.minX.rounded(), cardRect.minY == cardRect.minY.rounded(),
            cardRect.maxX == cardRect.maxX.rounded(), cardRect.maxY == cardRect.maxY.rounded()
        {
            let x0 = Int(cardRect.minX), y0 = Int(cardRect.minY)
            let x1 = Int(cardRect.maxX), y1 = Int(cardRect.maxY)
            let r = Int(ceil(radius))
            let ix0 = x0 + r, iy0 = y0 + r, ix1 = x1 - r, iy1 = y1 - r
            // Cap the 4 corner snapshots at 4 MiB total so extreme radii/scales stay within
            // `checkBudget`'s memory accounting and fall back to the bounded redraw path.
            let maxCornerSnapshotBytes = 4 * 1024 * 1024
            let (cornerPixels, pOverflow) = r.multipliedReportingOverflow(by: r)
            let (cornerBytes, bOverflow) = cornerPixels.multipliedReportingOverflow(by: 16)
            if ix1 > ix0 && iy1 > iy0 && !pOverflow && !bOverflow && cornerBytes <= maxCornerSnapshotBytes {
                let mask = CGMutablePath()
                mask.addRect(full)
                mask.addRect(CGRect(x: ix0, y: y0, width: ix1 - ix0, height: r))
                mask.addRect(CGRect(x: x0, y: iy0, width: x1 - x0, height: iy1 - iy0))
                mask.addRect(CGRect(x: ix0, y: iy1, width: ix1 - ix0, height: r))
                interiorMask = mask
                cornerBoxes = [
                    PixelRect(x: x0, y: y0, width: r, height: r),
                    PixelRect(x: ix1, y: y0, width: r, height: r),
                    PixelRect(x: x0, y: iy1, width: r, height: r),
                    PixelRect(x: ix1, y: iy1, width: r, height: r),
                ]
            } else {
                interiorMask = nil
                cornerBoxes = []
            }
        } else {
            interiorMask = nil
            cornerBoxes = []
        }

        try output.withTopLeftContext { (context: CGContext) throws(RenderError) in
            if opaqueSolid == nil {
                try drawBackground(
                    presentation.background, backgroundImage: backgroundImage, sanitizedContent: contentImage,
                    in: full, context)
            }
            if let shadow = presentation.shadow, shadow.opacity > 0 {
                var savedCorners: [(rect: CGRect, image: CGImage)] = []
                if !cornerBoxes.isEmpty, let space = RenderRaster.colorSpace {
                    // Snapshot only the 4 small r×r corner boxes (~10 KB) from the finished background
                    // so Step 3 restores exact gradient/dithered pixels under the rounded corners.
                    let rowBytes = context.bytesPerRow
                    if let buf = unsafe context.data {
                        for box in cornerBoxes {
                            let byteCount = box.width * box.height * 4
                            var bytes = Data(count: byteCount)
                            unsafe bytes.withUnsafeMutableBytes { dst in
                                guard let dBase = dst.baseAddress else { return }
                                for row in 0..<box.height {
                                    _ = unsafe memcpy(
                                        dBase.advanced(by: row * box.width * 4),
                                        buf.advanced(by: (box.y + row) * rowBytes + box.x * 4),
                                        box.width * 4)
                                }
                            }
                            if let provider = CGDataProvider(data: bytes as CFData),
                                // `decode: nil` passes no pointer.
                                let img = unsafe CGImage(
                                    width: box.width, height: box.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: box.width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: RenderRaster.bitmapInfo), provider: provider,
                                    decode: nil, shouldInterpolate: false, intent: .defaultIntent)
                            {
                                savedCorners.append(
                                    (CGRect(x: box.x, y: box.y, width: box.width, height: box.height), img))
                            }
                        }
                    }
                }
                let far = full.width + full.height + 64
                context.saveGState()
                if let interiorMask, savedCorners.count == cornerBoxes.count {
                    context.addPath(interiorMask)
                    context.clip(using: .evenOdd)
                }
                context.setShadow(
                    offset: CGSize(width: -far, height: -shadow.offsetY * scale), blur: shadow.radius * scale,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: min(max(shadow.opacity, 0), 1)))
                context.translateBy(x: far, y: 0)
                context.addPath(card)
                context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                context.fillPath()
                context.restoreGState()

                // Keep the shadow from showing through transparent content inside the card.
                context.saveGState()
                context.addPath(card)
                context.clip()
                context.setBlendMode(.copy)
                if interiorMask != nil, savedCorners.count == cornerBoxes.count {
                    context.interpolationQuality = .none
                    for corner in savedCorners {
                        DrawingPrimitives.drawUpright(corner.image, in: corner.rect, context)
                    }
                } else {
                    try drawBackground(
                        presentation.background, backgroundImage: backgroundImage, sanitizedContent: contentImage,
                        in: full, context)
                }
                context.restoreGState()
            }
            context.saveGState()
            context.addPath(card)
            context.clip()
            if let insetFill {
                context.setFillColor(insetFill.cgColor)
                context.fill(cardRect)
            }
            context.interpolationQuality = placement.scale == 1 ? .none : .high
            DrawingPrimitives.drawUpright(contentImage, in: drawFullRect, context)
            context.restoreGState()
        }
        return output
    }

    private static func decorate(
        _ raster: inout RenderRaster, with presentation: Presentation, scale: Double
    ) throws(RenderError) {
        guard presentation.border != nil || presentation.watermark != nil else { return }
        let output = CGRect(x: 0, y: 0, width: raster.width, height: raster.height)
        try raster.withTopLeftContext { (context: CGContext) throws(RenderError) in
            if let border = presentation.border {
                let inset = min(border.width * scale, min(output.width, output.height) / 2)
                let inner = output.insetBy(dx: inset, dy: inset)
                let ring = CGMutablePath()
                ring.addRect(output)
                if !inner.isEmpty { ring.addRect(inner) }
                context.addPath(ring)
                context.setFillColor(border.color.cgColor)
                context.fillPath(using: .evenOdd)
            }
            if let watermark = presentation.watermark {
                try drawWatermark(watermark, in: output, scale: scale, context)
            }
        }
    }

    private static func drawWatermark(
        _ watermark: Presentation.Watermark, in output: CGRect, scale: Double, _ context: CGContext
    ) throws(RenderError) {
        let shortSide = min(output.width, output.height)
        let fontSize = max(8, min(44 * scale, shortSide * 0.12))
        let text = Annotation.TextContent(
            origin: Point(x: 0, y: 0), string: watermark.text, fontSize: fontSize, appearance: .outlined)
        let layout: TextLayout.Operation
        do {
            layout = try TextLayout.operation(
                for: text, style: Annotation.Style(stroke: .black, lineWidth: max(0.6, fontSize * 0.07)))
        } catch {
            throw .textLayoutFailed(error)
        }
        let ink = layout.metrics.frame.cg
        let angle = watermark.rotationDegrees * .pi / 180
        let cosine = abs(cos(angle)), sine = abs(sin(angle))
        let rotatedWidth = ink.width * cosine + ink.height * sine
        let rotatedHeight = ink.width * sine + ink.height * cosine
        let interior = output.insetBy(dx: shortSide * 0.04, dy: shortSide * 0.04)
        guard rotatedWidth > 0, rotatedHeight > 0 else { throw .invalidGeometry }
        let fit = min(1, interior.width / rotatedWidth, interior.height / rotatedHeight)
        let halfWidth = rotatedWidth * fit / 2, halfHeight = rotatedHeight * fit / 2
        let left = interior.minX + halfWidth, right = interior.maxX - halfWidth
        let top = interior.minY + halfHeight, bottom = interior.maxY - halfHeight
        let center: CGPoint
        switch watermark.position {
        case .topLeft: center = CGPoint(x: left, y: top)
        case .topRight: center = CGPoint(x: right, y: top)
        case .center: center = CGPoint(x: output.midX, y: output.midY)
        case .bottomLeft: center = CGPoint(x: left, y: bottom)
        case .bottomRight: center = CGPoint(x: right, y: bottom)
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldSmoothFonts(false)
        context.setShouldAntialias(true)
        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: angle)
        context.scaleBy(x: fit, y: fit)
        context.translateBy(x: -ink.midX, y: -ink.midY)
        if watermark.opacity < 1 {
            // Composite the glyph fill and outline once at the chosen opacity.
            context.setAlpha(watermark.opacity)
            context.beginTransparencyLayer(in: ink, auxiliaryInfo: nil)
        }
        layout.draw(in: context)
        if watermark.opacity < 1 { context.endTransparencyLayer() }
    }

    private static func drawBackground(
        _ background: Presentation.Background, backgroundImage: CGImage?, sanitizedContent: CGImage,
        in rect: CGRect, _ context: CGContext
    ) throws(RenderError) {
        switch background {
        case .none:
            context.clear(rect)
        case .solid(let color):
            context.setFillColor(color.cgColor)
            context.fill(rect)
        case .blurredCapture:
            try drawBlurredCaptureBackdrop(sanitizedContent, in: rect, context)
        case .image:
            guard let backgroundImage, backgroundImage.width > 0, backgroundImage.height > 0 else {
                throw RenderError.missingPixels
            }
            let imgW = CGFloat(backgroundImage.width)
            let imgH = CGFloat(backgroundImage.height)
            let fillScale = max(rect.width / imgW, rect.height / imgH)
            let drawW = imgW * fillScale
            let drawH = imgH * fillScale
            let drawRect = CGRect(
                x: rect.midX - drawW / 2, y: rect.midY - drawH / 2, width: drawW, height: drawH)
            context.saveGState()
            context.clip(to: rect)
            context.interpolationQuality = .high
            DrawingPrimitives.drawUpright(backgroundImage, in: drawRect, context)
            context.restoreGState()
        case .linearGradient(let from, let to, let angleDegrees):
            // The locations array is valid for the call and has one entry per color.
            guard angleDegrees.isFinite, let space = RenderRaster.colorSpace,
                let gradient = unsafe CGGradient(
                    colorsSpace: space,
                    colors: [from.cgColor, to.cgColor] as CFArray,
                    locations: [0, 1])
            else { throw RenderError.allocationFailed }
            // Reduce modulo 360 before multiplying by pi so extreme finite angles never overflow.
            let radians = angleDegrees.truncatingRemainder(dividingBy: 360) * .pi / 180
            let dx = cos(radians), dy = sin(radians)
            let half = (abs(rect.width * dx) + abs(rect.height * dy)) / 2
            let center = CGPoint(x: rect.midX, y: rect.midY)
            context.drawLinearGradient(
                gradient, start: CGPoint(x: center.x - dx * half, y: center.y - dy * half),
                end: CGPoint(x: center.x + dx * half, y: center.y + dy * half),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        case .radialGradient(let center, let edge):
            // The locations array is valid for the call and has one entry per color.
            guard let space = RenderRaster.colorSpace,
                let gradient = unsafe CGGradient(
                    colorsSpace: space,
                    colors: [center.cgColor, edge.cgColor] as CFArray,
                    locations: [0, 1])
            else { throw RenderError.allocationFailed }
            let middle = CGPoint(x: rect.midX, y: rect.midY)
            context.drawRadialGradient(
                gradient, startCenter: middle, startRadius: 0, endCenter: middle,
                endRadius: hypot(rect.width, rect.height) / 2, options: [.drawsAfterEndLocation])
        }
    }

    /// Ambient blurred backdrop computed strictly from the post-mask sanitized `contentImage`
    /// (`RED-01` safe): downscales to <= 64 px wide, runs a 3-pass box blur, draws aspect-fill
    /// with high-quality interpolation, and applies a subtle dark scrim so light captures pop.
    private static func drawBlurredCaptureBackdrop(
        _ sanitizedContent: CGImage, in rect: CGRect, _ context: CGContext
    ) throws(RenderError) {
        let srcW = sanitizedContent.width
        let srcH = sanitizedContent.height
        guard srcW > 0, srcH > 0 else { throw RenderError.missingPixels }
        let thumbW = max(1, min(64, srcW))
        let thumbH = max(1, min(64, Int((Double(srcH) * Double(thumbW) / Double(srcW)).rounded())))
        var ambient = try RenderRaster(width: thumbW, height: thumbH)
        try ambient.withTopLeftContext { ctx in
            ctx.interpolationQuality = .medium
            DrawingPrimitives.drawUpright(
                sanitizedContent, in: CGRect(x: 0, y: 0, width: thumbW, height: thumbH), ctx)
        }
        RenderEffects.blur(&ambient, rect: ambient.bounds, radius: 5)
        guard let blurred = ambient.makeImage() else { throw RenderError.allocationFailed }
        let imgW = CGFloat(blurred.width)
        let imgH = CGFloat(blurred.height)
        let fillScale = max(rect.width / imgW, rect.height / imgH)
        let drawW = imgW * fillScale
        let drawH = imgH * fillScale
        let drawRect = CGRect(
            x: rect.midX - drawW / 2, y: rect.midY - drawH / 2, width: drawW, height: drawH)
        context.saveGState()
        context.clip(to: rect)
        context.interpolationQuality = .high
        DrawingPrimitives.drawUpright(blurred, in: drawRect, context)
        // The card's interior is redrawn with `.copy`, which would leave only the scrim there.
        context.setBlendMode(.normal)
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14))
        context.fill(rect)
        context.restoreGState()
    }
}

extension AffineMap {
    var cg: CGAffineTransform { CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty) }
}
