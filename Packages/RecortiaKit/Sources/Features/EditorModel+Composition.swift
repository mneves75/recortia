import Domain
import Foundation
import Imaging

// Composition (FR-12) and presentation (FR-13). Layers scale uniformly only (the model has one
// scale per layer), so no operation here can stretch an aspect ratio. Every change is one undo step.
extension EditorModel {
    static let comparisonOpacity = 0.5
    public static let sideBySideSpacing = 24.0

    /// Imports an image through the bounded import services and adds it as a layer, centered and
    /// scaled down uniformly to fit the canvas when it is larger. Needs no screen access.
    @discardableResult
    public func addImageLayer(from source: ImportSource) async -> Bool {
        await addImageLayer(readSource: { source })
    }

    /// A drop's bytes are requested only after the shared importer admits its lazy reader.
    @discardableResult
    public func addImageLayer(readSource: () throws(ImportFailure) -> ImportSource) async -> Bool {
        guard let admission = admitDroppedImage(readSource: readSource) else { return false }
        return await addImageLayer(admitted: admission)
    }

    /// Admits a drop while it is performed, so its pasteboard is read while still valid and only
    /// after the shared importer has a free slot (IO-01). Posts the failure and returns nil when
    /// the drop is refused; otherwise pass the admission to `addImageLayer(admitted:)`.
    public func admitDroppedImage(readSource: () throws(ImportFailure) -> ImportSource) -> ImportAdmission? {
        guard !isClosed, admitsAction(explaining: true) else { return nil }
        do throws(ImportFailure) {
            return try environment.imageImporter.admit(readSource: readSource)
        } catch {
            post(.importFailed(error))
            return nil
        }
    }

    /// Decodes an admitted image and adds it as a layer. Always frees the importer's slot.
    @discardableResult
    public func addImageLayer(admitted admission: ImportAdmission) async -> Bool {
        guard !isClosed, admitsAction() else {
            environment.imageImporter.release(admission)
            return false
        }
        let info: ImageAssetInfo, begun = noticeSerial
        do throws(ImportFailure) {
            info = try await environment.imageImporter.importImage(admission)
        } catch {
            post(.importFailed(error), begun: begun)
            return false
        }
        guard !isClosed else {
            environment.assets.release(info.id)
            return false
        }
        let canvas = document.canvasSize
        let width = Double(info.pixelSize.width), height = Double(info.pixelSize.height)
        guard width > 0, height > 0 else {
            environment.assets.release(info.id)
            return false
        }
        let scale = min(1, canvas.width / width, canvas.height / height)
        let layer = ImageLayer(
            assetID: info.id,
            placement: LayerPlacement(
                translation: Point(x: (canvas.width - width * scale) / 2, y: (canvas.height - height * scale) / 2),
                scale: scale))
        endContinuousChange()
        let ok = edit("Add Image") { document in
            document.assets[info.id] = info
            document.layers.append(layer)
        }
        if ok {
            knownAssets.insert(info.id)
            selection = [.layer(layer.id)]
        } else {
            environment.assets.release(info.id)
        }
        return ok
    }

    public func setLayerOpacity(_ opacity: Double, for id: LayerID) {
        guard let value = (0.0...1).admit(opacity) else { return }
        edit("Layer Opacity") { document in
            guard let index = document.layers.firstIndex(where: { $0.id == id }) else { return }
            document.layers[index].opacity = value
        }
    }

    /// Uniform scale about the layer's top-left corner.
    public func setLayerScale(_ scale: Double, for id: LayerID) {
        guard scale.isFinite, scale > 0 else { return }
        let value = min(max(scale, 0.01), 16)
        edit("Layer Scale") { document in
            guard let index = document.layers.firstIndex(where: { $0.id == id }) else { return }
            document.layers[index].placement.scale = value
        }
    }

    public var isComparingTransparency: Bool {
        let layers = document.layers
        return layers.count >= 2 && layers.last?.opacity == Self.comparisonOpacity
    }

    /// Transparency comparison: the top image at 50 % over the others, or back to opaque.
    public func toggleTransparencyComparison() {
        guard document.layers.count >= 2 else { return }
        let comparing = isComparingTransparency
        endContinuousChange()
        edit("Compare") { document in
            guard let last = document.layers.indices.last else { return }
            document.layers[last].opacity = comparing ? 1 : Self.comparisonOpacity
        }
    }

    /// Side-by-side preset: every image scaled uniformly to the first image's height, laid out
    /// left to right with `spacing`, and the canvas resized to fit them exactly.
    public func arrangeSideBySide(spacing: Double = sideBySideSpacing) {
        guard document.layers.count >= 2, spacing.isFinite, spacing >= 0 else { return }
        endContinuousChange()
        edit("Side by Side") { document in
            guard let first = document.layers.first, let firstAsset = document.assets[first.assetID] else { return }
            let targetHeight = first.documentBounds(assetSize: firstAsset.pixelSize).height
            guard targetHeight > 0 else { return }
            var x = 0.0
            for index in document.layers.indices {
                guard let asset = document.assets[document.layers[index].assetID] else {
                    throw DocumentError.unknownAsset
                }
                document.layers[index].placement.rotation = 0
                let visible = document.layers[index].visibleSourceRect(assetSize: asset.pixelSize)
                guard visible.height > 0 else { throw DocumentError.invalidGeometry }
                document.layers[index].placement.scale = targetHeight / Double(visible.height)
                document.layers[index].placement.translation = Point(x: x, y: 0)
                x += document.layers[index].documentBounds(assetSize: asset.pixelSize).width + spacing
            }
            document.canvasSize = Size(width: (x - spacing).rounded(.up), height: targetHeight.rounded(.up))
            document.crop = nil
        }
    }

    /// Grows the canvas to contain every layer and object, shifting everything when content
    /// extends past the top or left edge. Never shrinks it.
    public func fitCanvasToContent() {
        endContinuousChange()
        edit("Fit Canvas") { document in
            var union = document.canvasRect
            for layer in document.layers {
                guard let asset = document.assets[layer.assetID] else { continue }
                union = union.union(layer.documentBounds(assetSize: asset.pixelSize))
            }
            for annotation in document.annotations {
                guard let frame = EditorGeometry.frame(of: annotation) else { throw DocumentError.invalidGeometry }
                union = union.union(frame)
            }
            for callout in document.callouts {
                if let frame = EditorGeometry.frame(of: .callout(callout.id), in: document) {
                    union = union.union(frame)
                }
            }
            for mask in document.masks { union = union.union(mask.outputRect) }
            for effect in document.obfuscations { union = union.union(effect.rect) }
            let dx = max(0, -union.minX).rounded(.up), dy = max(0, -union.minY).rounded(.up)
            try Self.shiftContent(&document, dx: dx, dy: dy)
            document.canvasSize = Size(
                width: (max(union.maxX, document.canvasSize.width) + dx).rounded(.up),
                height: (max(union.maxY, document.canvasSize.height) + dy).rounded(.up))
        }
    }

    /// Adds empty canvas around the content; top/left margins shift the content.
    public func expandCanvas(top: Double = 0, left: Double = 0, bottom: Double = 0, right: Double = 0) {
        let margins = [top, left, bottom, right]
        guard margins.allSatisfy({ $0.isFinite && $0 >= 0 }), margins.contains(where: { $0 > 0 }) else { return }
        let t = top.rounded(), l = left.rounded(), b = bottom.rounded(), r = right.rounded()
        endContinuousChange()
        edit("Expand Canvas") { document in
            try Self.shiftContent(&document, dx: l, dy: t)
            document.canvasSize = Size(
                width: document.canvasSize.width + l + r, height: document.canvasSize.height + t + b)
        }
    }

    /// Moves every object by whole pixels. Masks keep their source regions: the layers they are
    /// bound to move by the same amount.
    static func shiftContent(_ document: inout Document, dx: Double, dy: Double) throws {
        guard dx != 0 || dy != 0 else { return }
        for index in document.layers.indices {
            document.layers[index].placement.translation =
                document.layers[index].placement.translation.offset(dx: dx, dy: dy)
        }
        document.annotations = try document.annotations.map {
            let translated = $0.translated(dx: dx, dy: dy)
            try validateArrow(translated)
            return translated
        }
        for index in document.masks.indices {
            document.masks[index].outputRect = document.masks[index].outputRect.offsetBy(dx: dx, dy: dy)
        }
        for index in document.obfuscations.indices {
            document.obfuscations[index].rect = document.obfuscations[index].rect.offsetBy(dx: dx, dy: dy)
        }
        for index in document.callouts.indices {
            document.callouts[index].kind = translated(document.callouts[index].kind, dx: dx, dy: dy, movesSource: true)
        }
        document.crop = document.crop?.offsetBy(dx: dx, dy: dy)
    }

    /// Aligns the selection to the canvas (one item) or to the selection's bounds (several).
    public func align(_ alignment: EditorAlignment) {
        guard textEditing == nil else { return }
        let items = orderedSelection
        let frames = items.compactMap { item in frame(of: item).map { (item, $0) } }
        guard let first = frames.first else { return }
        let reference =
            frames.count == 1 ? document.canvasRect : frames.dropFirst().reduce(first.1) { $0.union($1.1) }
        endContinuousChange()
        var deltas: [EditorItemID: (dx: Double, dy: Double)] = [:]
        for (item, frame) in frames {
            switch alignment {
            case .left: deltas[item] = (reference.minX - frame.minX, 0)
            case .horizontalCenter: deltas[item] = (reference.midX - frame.midX, 0)
            case .right: deltas[item] = (reference.maxX - frame.maxX, 0)
            case .top: deltas[item] = (0, reference.minY - frame.minY)
            case .verticalCenter: deltas[item] = (0, reference.midY - frame.midY)
            case .bottom: deltas[item] = (0, reference.maxY - frame.maxY)
            }
        }
        // Every delta comes from the same starting frames and lands in one pass (R4-01).
        edit("Align") { document in try Self.move(&document, by: deltas) }
    }

    // MARK: Presentation

    static let presentationRange: ClosedRange<Double> = 0...512

    public func setBackground(_ background: Presentation.Background) {
        if case .linearGradient(_, _, let angle) = background {
            guard angle.isFinite else { return }
        }
        backgroundChoice += 1
        edit("Background", inPreview: true) { document in
            document.presentation.background = background
            Self.pruneUnusedAssets(&document)
        }
    }

    public func setPadding(_ padding: Double) {
        guard let value = Self.presentationRange.admit(padding) else { return }
        edit("Padding", inPreview: true) { $0.presentation.padding = value }
    }

    public func setCornerRadius(_ radius: Double) {
        guard let value = Self.presentationRange.admit(radius) else { return }
        edit("Corner Radius", inPreview: true) { $0.presentation.cornerRadius = value }
    }

    public func setShadow(_ shadow: Presentation.Shadow?) {
        if let shadow {
            guard shadow.radius.isFinite, shadow.radius >= 0, shadow.offsetY.isFinite, shadow.opacity.isFinite else {
                return
            }
        }
        edit("Shadow", inPreview: true) { $0.presentation.shadow = shadow }
    }

    /// The output ratio the background grows to (FR-13); the padding stays a minimum.
    public func setAspect(_ aspect: FramingAspect) {
        edit("Aspect Ratio", inPreview: true) { $0.presentation.aspect = aspect }
    }

    public func setBalancesContent(_ balances: Bool) {
        edit("Balance", inPreview: true) { $0.presentation.balancesContent = balances }
    }

    /// Aligns the content inside an aspect-constrained framed output (G-08).
    public func setFramingAlignment(_ alignment: FramingAlignment) {
        edit("Alignment", inPreview: true) { $0.presentation.alignment = alignment }
    }

    /// Sets free offset and scale for the framed content card (bleed / post composition, FR-13).
    public func setFramingPlacement(_ placement: FramingPlacement) {
        guard placement.isValid else { return }
        edit("Placement", inPreview: true) { $0.presentation.placement = placement }
    }

    /// Applies a named bleed or centered placement preset in one undoable edit (FR-13).
    public func applyPlacementPreset(_ preset: FramingPlacement.Preset) {
        setFramingPlacement(preset.placement)
    }

    /// Imports a local image through the bounded importer and sets it as the document's
    /// presentation background (FR-13). Never persisted to `UserDefaults`.
    @discardableResult
    public func setBackgroundImage(from source: ImportSource) async -> Bool {
        guard !isClosed, admitsAction(explaining: true) else { return false }
        let admission: ImportAdmission
        do throws(ImportFailure) {
            admission = try environment.imageImporter.admit(readSource: { source })
        } catch {
            post(.importFailed(error))
            return false
        }
        backgroundChoice += 1
        let choice = backgroundChoice
        let info: ImageAssetInfo, begun = noticeSerial
        do throws(ImportFailure) {
            info = try await environment.imageImporter.importImage(admission)
        } catch {
            if choice == backgroundChoice { post(.importFailed(error), begun: begun) }
            return false
        }
        // A background chosen while the image was read is the newer choice.
        guard !isClosed, choice == backgroundChoice else {
            environment.assets.release(info.id)
            return false
        }
        endContinuousChange()
        let ok = edit("Background Image", inPreview: true) { document in
            document.assets[info.id] = info
            document.presentation.background = .image(info.id)
            Self.pruneUnusedAssets(&document)
        }
        if ok {
            knownAssets.insert(info.id)
        } else {
            environment.assets.release(info.id)
        }
        return ok
    }

    static func pruneUnusedAssets(_ document: inout Document) {
        var referenced = Set(document.layers.map(\.assetID))
        if case .image(let bgID) = document.presentation.background { referenced.insert(bgID) }
        for id in Array(document.assets.keys) where !referenced.contains(id) {
            document.assets.removeValue(forKey: id)
        }
    }

    /// Adds or removes an inner mat around the content inside the rounded card (G-08).
    public func setFramingInset(_ inset: Presentation.Inset?) {
        guard inset?.isValid != false else { return }
        edit("Inset", inPreview: true) { $0.presentation.inset = inset }
    }

    public func setFramingBorder(_ border: Presentation.Border?) {
        guard border?.isValid != false else { return }
        edit("Border", inPreview: true) { $0.presentation.border = border }
    }

    @discardableResult
    public func setFramingWatermark(_ watermark: Presentation.Watermark?) -> Bool {
        var admitted = watermark
        if var value = admitted {
            guard let text = Presentation.Watermark.normalizedText(value.text) else { return false }
            value.text = text
            guard value.isValid else { return false }
            admitted = value
        }
        return edit("Watermark", inPreview: true) { $0.presentation.watermark = admitted }
    }

    /// The framing new captures open with; nil until one is saved. Open documents never change.
    public var defaultFraming: Presentation? { environment.settings.preferences.defaultFraming }

    /// Saves this document's framing as the default for new captures. Not a document edit.
    @discardableResult
    public func saveDefaultFraming() -> Bool {
        guard let framing = document.presentation.validSavedFraming else { return false }
        return keep { $0.defaultFraming = framing }
    }

    @discardableResult
    public func resetDefaultFraming() -> Bool {
        keep { $0.defaultFraming = nil }
    }

    public var framingRecipes: [FramingRecipe] { environment.settings.preferences.framingRecipes?.entries ?? [] }

    public func applyFramingRecipe(_ id: UUID) throws(FramingRecipes.Failure) {
        guard let recipe = framingRecipes.first(where: { $0.id == id }) else { throw .unavailable }
        backgroundChoice += 1
        let ok = edit("Framing Recipe", inPreview: true) { document in
            document.presentation = recipe.presentation
            Self.pruneUnusedAssets(&document)
        }
        guard ok else { throw .unavailable }
    }

    public func saveFramingRecipe(named name: String) throws(FramingRecipes.Failure) -> UUID {
        try changeFramingRecipes { recipes throws(FramingRecipes.Failure) in
            try recipes.save(named: name, presentation: document.presentation)
        }
    }

    public func renameFramingRecipe(_ id: UUID, to name: String) throws(FramingRecipes.Failure) {
        try changeFramingRecipes { recipes throws(FramingRecipes.Failure) in try recipes.rename(id, to: name) }
    }

    public func removeFramingRecipe(_ id: UUID) throws(FramingRecipes.Failure) {
        try changeFramingRecipes { recipes throws(FramingRecipes.Failure) in try recipes.remove(id) }
    }

    private func changeFramingRecipes<Result>(
        _ change: (inout FramingRecipes) throws(FramingRecipes.Failure) -> Result
    ) throws(FramingRecipes.Failure) -> Result {
        var recipes = environment.settings.preferences.framingRecipes ?? FramingRecipes()
        let result = try change(&recipes)
        guard keep({ $0.framingRecipes = recipes }) else { throw .notSaved }
        return result
    }

    public func setSpotlightDim(_ dim: Double, for id: CalloutID) {
        guard let value = (0.0...1).admit(dim) else { return }
        edit("Spotlight") { document in
            guard let index = document.callouts.firstIndex(where: { $0.id == id }),
                case .spotlight(let rect, _) = document.callouts[index].kind
            else { return }
            document.callouts[index].kind = .spotlight(rect, dimOpacity: value)
        }
    }

    /// Blur radius or pixel block size of a cosmetic effect.
    public func setObfuscationAmount(_ amount: Double, for id: MaskID) {
        guard let value = (1.0...128).admit(amount) else { return }
        edit("Effect Strength") { document in
            guard let index = document.obfuscations.firstIndex(where: { $0.id == id }) else { return }
            switch document.obfuscations[index].style {
            case .blur: document.obfuscations[index].style = .blur(radius: value)
            case .pixelate: document.obfuscations[index].style = .pixelate(blockSize: value)
            case .erase: break
            }
        }
    }
}
