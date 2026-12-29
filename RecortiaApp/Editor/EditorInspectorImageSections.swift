import CoreGraphics
import Domain
import Features
import Imaging
import SwiftUI

// MARK: - Image

struct SizeSection: View {
    let model: EditorModel

    var body: some View {
        let document = model.document
        Section {
            LabeledContent(String(localized: "Canvas", table: "Editor")) {
                Text(EditorFormat.size(document.canvasSize)).monospacedDigit()
            }
            LabeledContent(String(localized: "Crop", table: "Editor")) {
                HStack {
                    Text(
                        document.crop.map { EditorFormat.size($0.size) }
                            ?? String(localized: "None", table: "Editor")
                    )
                    .monospacedDigit()
                    Button(String(localized: "Reset", table: "Editor")) { model.setCrop(nil) }
                        .disabled(document.crop == nil)
                }
            }
            Stepper(
                value: Binding(get: { document.resizeScale * 100 }, set: { model.setResizeScale($0 / 100) }),
                in: (EditorModel.resizeRange.lowerBound * 100)...(EditorModel.resizeRange.upperBound * 100), step: 10
            ) {
                let output = document.outputPixelSize(exportScale: 1)
                Text(
                    String(
                        localized:
                            "Output: \(EditorFormat.percent(document.resizeScale * 100)), \(output.width) × \(output.height) px",
                        table: "Editor"))
            }
            ButtonRow {
                Button(String(localized: "Fit Canvas to Content", table: "Editor")) { model.fitCanvasToContent() }
                Button(String(localized: "Add Margin", table: "Editor")) {
                    model.expandCanvas(top: 40, left: 40, bottom: 40, right: 40)
                }
                .help(String(localized: "Add 40 pixels of empty canvas on every side", table: "Editor"))
            }
        } header: {
            Text(String(localized: "Canvas Size", table: "Editor"))
        }
    }
}

struct FramingDecorationSection: View {
    let model: EditorModel
    let coalescer: ChangeCoalescer
    @State private var expanded = false

    var body: some View {
        Section {
            InspectorDisclosureButton(
                title: String(localized: "Output Decoration", table: "Editor"), expanded: $expanded
            )
            .accessibilityIdentifier("image.decoration")
            if expanded {
                FramingDecorationControls(model: model, coalescer: coalescer)
            }
        }
    }
}

private struct FramingDecorationControls: View {
    let model: EditorModel
    let coalescer: ChangeCoalescer
    @State private var draft = ""
    @State private var refusedText = false

    var body: some View {
        let presentation = model.document.presentation
        Group {
            decorationControls(presentation)
        }
        .onChange(of: presentation.watermark?.text, initial: true) { _, current in
            draft = current ?? ""
            refusedText = false
        }
    }

    @ViewBuilder
    private func decorationControls(_ presentation: Presentation) -> some View {
        Toggle(
            String(localized: "Border", table: "Editor"),
            isOn: Binding(
                get: { presentation.border != nil },
                set: { model.setFramingBorder($0 ? Presentation.Border() : nil) })
        )
        .accessibilityIdentifier("image.decoration.border")
        if let border = presentation.border {
            UndoableSlider(
                title: String(localized: "Border width", table: "Editor"),
                value: border.width, range: Presentation.Border.widthRange, model: model
            ) { width in
                updateBorder { $0.width = width.rounded() }
            }
            ColorPicker(
                String(localized: "Border color", table: "Editor"),
                selection: colorBinding(
                    { border.color },
                    { color in coalescer.run(model) { updateBorder { $0.color = color } } }))
        }
        TextField(String(localized: "Watermark text", table: "Editor"), text: $draft)
            .accessibilityIdentifier("image.decoration.watermark")
            .onSubmit(applyWatermark)
            .onChange(of: draft) { refusedText = false }
        ButtonRow {
            Button(String(localized: "Apply Watermark", table: "Editor"), action: applyWatermark)
                .accessibilityIdentifier("image.decoration.applyWatermark")
            if presentation.watermark != nil {
                Button(String(localized: "Remove Watermark", table: "Editor")) {
                    model.setFramingWatermark(nil)
                }
            }
        }
        if refusedText {
            Text(String(localized: "Enter one line of watermark text up to 256 bytes.", table: "Editor"))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("image.decoration.textError")
        }
        if let watermark = presentation.watermark {
            watermarkControls(watermark)
        }
    }

    @ViewBuilder
    private func watermarkControls(_ watermark: Presentation.Watermark) -> some View {
        Picker(
            String(localized: "Watermark position", table: "Editor"),
            selection: Binding(
                get: { watermark.position }, set: { position in updateWatermark { $0.position = position } })
        ) {
            Text(String(localized: "Top Left", table: "Editor")).tag(Presentation.Watermark.Position.topLeft)
            Text(String(localized: "Top Right", table: "Editor")).tag(Presentation.Watermark.Position.topRight)
            Text(String(localized: "Center", table: "Editor")).tag(Presentation.Watermark.Position.center)
            Text(String(localized: "Bottom Left", table: "Editor")).tag(Presentation.Watermark.Position.bottomLeft)
            Text(String(localized: "Bottom Right", table: "Editor")).tag(Presentation.Watermark.Position.bottomRight)
        }
        UndoableSlider(
            title: String(localized: "Watermark opacity (%)", table: "Editor"),
            value: watermark.opacity * 100, range: 5...100, model: model
        ) { value in
            updateWatermark { $0.opacity = value / 100 }
        }
        UndoableSlider(
            title: String(localized: "Watermark rotation (°)", table: "Editor"),
            value: watermark.rotationDegrees, range: Presentation.Watermark.rotationRange, model: model
        ) { value in
            updateWatermark { $0.rotationDegrees = value.rounded() }
        }
    }

    private func applyWatermark() {
        var watermark = model.document.presentation.watermark ?? Presentation.Watermark(text: draft)
        watermark.text = draft
        refusedText = !model.setFramingWatermark(watermark)
    }

    private func updateBorder(_ edit: (inout Presentation.Border) -> Void) {
        guard var border = model.document.presentation.border else { return }
        edit(&border)
        model.setFramingBorder(border)
    }

    private func updateWatermark(_ edit: (inout Presentation.Watermark) -> Void) {
        guard var watermark = model.document.presentation.watermark else { return }
        edit(&watermark)
        model.setFramingWatermark(watermark)
    }
}

struct BackgroundSection: View {
    let model: EditorModel
    let coalescer: ChangeCoalescer

    private enum BackgroundKind: Hashable { case plain, solid, gradient, radial, blurredCapture, image }

    var body: some View {
        let presentation = model.document.presentation
        Section {
            Picker(
                String(localized: "Background", table: "Editor"),
                selection: Binding(get: { kind(presentation.background) }, set: { setKind($0, presentation) })
            ) {
                Text(String(localized: "None", table: "Editor")).tag(BackgroundKind.plain)
                Text(String(localized: "Color", table: "Editor")).tag(BackgroundKind.solid)
                Text(String(localized: "Gradient", table: "Editor")).tag(BackgroundKind.gradient)
                Text(String(localized: "Radial Gradient", table: "Editor")).tag(BackgroundKind.radial)
                Text(String(localized: "Blurred Capture", table: "Editor")).tag(BackgroundKind.blurredCapture)
                Text(String(localized: "Image", table: "Editor")).tag(BackgroundKind.image)
            }
            .accessibilityIdentifier("image.background")
            BackgroundSwatches(model: model, current: presentation.background)
            switch presentation.background {
            case .none, .blurredCapture:
                EmptyView()
            case .solid(let color):
                backgroundColorPicker(String(localized: "Background color", table: "Editor"), color) { .solid($0) }
            case .linearGradient(let from, let to, let angle):
                backgroundColorPicker(String(localized: "Start color", table: "Editor"), from) {
                    .linearGradient(from: $0, to: to, angleDegrees: angle)
                }
                backgroundColorPicker(String(localized: "End color", table: "Editor"), to) {
                    .linearGradient(from: from, to: $0, angleDegrees: angle)
                }
            case .radialGradient(let center, let edge):
                backgroundColorPicker(String(localized: "Center color", table: "Editor"), center) {
                    .radialGradient(center: $0, edge: edge)
                }
                backgroundColorPicker(String(localized: "Edge color", table: "Editor"), edge) {
                    .radialGradient(center: center, edge: $0)
                }
            case .image:
                Button(String(localized: "Choose Background Image…", table: "Editor")) {
                    chooseBackgroundImage()
                }
                .accessibilityIdentifier("image.backgroundImage.choose")
            }
            Picker(
                String(localized: "Aspect Ratio", table: "Editor"),
                selection: Binding(get: { presentation.aspect }, set: { model.setAspect($0) })
            ) {
                ForEach(FramingAspect.allCases, id: \.self) { aspect in
                    if let ratio = aspect.ratio {
                        Text(verbatim: "\(ratio.width):\(ratio.height)").tag(aspect)
                    } else {
                        Text(String(localized: "Free", table: "Editor")).tag(aspect)
                    }
                }
            }
            .accessibilityIdentifier("image.aspect")
            if presentation.aspect != .free {
                Toggle(
                    String(localized: "Balance", table: "Editor"),
                    isOn: Binding(get: { presentation.balancesContent }, set: { model.setBalancesContent($0) })
                )
                .accessibilityIdentifier("image.balance")
                Picker(
                    String(localized: "Alignment", table: "Editor"),
                    selection: Binding(get: { presentation.alignment }, set: { model.setFramingAlignment($0) })
                ) {
                    ForEach(FramingAlignment.allCases, id: \.self) { alignment in
                        Text(EditorStrings.name(alignment)).tag(alignment)
                    }
                }
                .accessibilityIdentifier("image.alignment")
            }
            if presentation.background != .none || presentation.aspect != .free || presentation.padding > 0 {
                Picker(
                    String(localized: "Placement", table: "Editor"),
                    selection: Binding(
                        get: {
                            FramingPlacement.Preset.allCases.first { $0.placement == presentation.placement }
                                ?? .centered
                        },
                        set: { model.applyPlacementPreset($0) })
                ) {
                    Text(String(localized: "Centered", table: "Editor")).tag(FramingPlacement.Preset.centered)
                    Text(String(localized: "Bleed Right", table: "Editor")).tag(FramingPlacement.Preset.bleedRight)
                    Text(String(localized: "Bleed Left", table: "Editor")).tag(FramingPlacement.Preset.bleedLeft)
                    Text(String(localized: "Bleed Bottom", table: "Editor")).tag(FramingPlacement.Preset.bleedBottom)
                    Text(String(localized: "Bleed Top", table: "Editor")).tag(FramingPlacement.Preset.bleedTop)
                }
                .accessibilityIdentifier("image.placementPreset")
                UndoableSlider(
                    title: String(localized: "Content scale", table: "Editor"),
                    value: presentation.placement.scale, range: FramingPlacement.scaleRange, model: model
                ) { scale in
                    var updated = presentation.placement
                    updated.scale = (scale * 100).rounded() / 100
                    model.setFramingPlacement(updated)
                }
            }
            UndoableSlider(
                title: String(localized: "Padding", table: "Editor"), value: presentation.padding, range: 0...256,
                model: model
            ) { model.setPadding($0.rounded()) }
            UndoableSlider(
                title: String(localized: "Corner radius", table: "Editor"), value: presentation.cornerRadius,
                range: 0...128, model: model
            ) { model.setCornerRadius($0.rounded()) }
            Toggle(
                String(localized: "Inset", table: "Editor"),
                isOn: Binding(
                    get: { presentation.inset != nil },
                    set: { model.setFramingInset($0 ? Presentation.Inset() : nil) })
            )
            .accessibilityIdentifier("image.inset")
            if let inset = presentation.inset {
                UndoableSlider(
                    title: String(localized: "Inset width", table: "Editor"), value: inset.width,
                    range: Presentation.Inset.widthRange, model: model
                ) { width in
                    var updated = inset
                    updated.width = width.rounded()
                    model.setFramingInset(updated)
                }
                Toggle(
                    String(localized: "Match image edge", table: "Editor"),
                    isOn: Binding(
                        get: { inset.color == nil },
                        set: { auto in
                            var updated = inset
                            updated.color = auto ? nil : .white
                            model.setFramingInset(updated)
                        })
                )
                .accessibilityIdentifier("image.insetAutoColor")
                if let color = inset.color {
                    ColorPicker(
                        String(localized: "Inset color", table: "Editor"),
                        selection: colorBinding(
                            { color },
                            { c in
                                coalescer.run(model) {
                                    var updated = inset
                                    updated.color = c
                                    model.setFramingInset(updated)
                                }
                            }),
                        supportsOpacity: false)
                }
            }
            Toggle(
                String(localized: "Shadow", table: "Editor"),
                isOn: Binding(
                    get: { presentation.shadow != nil },
                    set: { model.setShadow($0 ? Presentation.Shadow() : nil) }))
            Toggle(
                String(localized: "Show output preview", table: "Editor"),
                isOn: Binding(get: { model.showsOutputPreview }, set: { model.setShowsOutputPreview($0) })
            )
            .help(String(localized: "Show exactly what Copy and Save produce, including framing", table: "Editor"))
            ButtonRow {
                Button(String(localized: "Save as Default Framing", table: "Editor")) { model.saveDefaultFraming() }
                    .disabled(
                        presentation.validSavedFraming == nil || model.defaultFraming == presentation
                            || !model.canKeepPreferences
                    )
                    .accessibilityIdentifier("image.saveDefaultFraming")
                Button(String(localized: "Reset Default Framing", table: "Editor")) { model.resetDefaultFraming() }
                    .disabled(model.defaultFraming == nil || !model.canKeepPreferences)
                    .accessibilityIdentifier("image.resetDefaultFraming")
            }
            HStack(spacing: 6) {
                Text(String(localized: "Split Carousel", table: "Editor"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                ForEach([2, 3, 4], id: \.self) { count in
                    Button {
                        exportCarousel(count: count)
                    } label: {
                        Text(verbatim: "\(count)×")
                    }
                    .controlSize(.small)
                    .disabled(!model.canStartExport)
                    .accessibilityIdentifier("image.carouselSplit.\(count)")
                }
            }
            FramingRecipesControls(model: model)
        } header: {
            Text(String(localized: "Framing", table: "Editor"))
        }
    }

    private func backgroundColorPicker(
        _ title: String, _ color: RGBA, _ update: @escaping @MainActor @Sendable (RGBA) -> Presentation.Background
    ) -> some View {
        ColorPicker(
            title,
            selection: colorBinding({ color }, { c in coalescer.run(model) { model.setBackground(update(c)) } }),
            supportsOpacity: false)
    }

    private func kind(_ background: Presentation.Background) -> BackgroundKind {
        switch background {
        case .none: .plain
        case .solid: .solid
        case .linearGradient: .gradient
        case .radialGradient: .radial
        case .blurredCapture: .blurredCapture
        case .image: .image
        }
    }

    private func setKind(_ kind: BackgroundKind, _ presentation: Presentation) {
        switch kind {
        case .plain: model.setBackground(.none)
        // Neutral graphite defaults: they frame any screenshot without tinting it.
        case .solid: model.setBackground(.solid(RGBA(r: 72, g: 72, b: 74)))
        case .gradient:
            model.setBackground(
                .linearGradient(from: RGBA(r: 99, g: 99, b: 102), to: RGBA(r: 44, g: 44, b: 46), angleDegrees: 135))
        case .radial:
            model.setBackground(.radialGradient(center: RGBA(r: 99, g: 99, b: 102), edge: RGBA(r: 44, g: 44, b: 46)))
        case .blurredCapture:
            model.setBackground(.blurredCapture)
        case .image:
            chooseBackgroundImage()
        }
    }

    private func chooseBackgroundImage() {
        Task {
            guard let url = await FilePanelPresenter.openImage() else { return }
            _ = await model.setBackgroundImage(from: .file(url))
        }
    }

    private func exportCarousel(count: Int) {
        Task {
            guard let folder = await FilePanelPresenter.chooseFolder(prompt: "Export Slices") else { return }
            _ = await model.exportCarouselSlices(count: count, to: folder)
        }
    }
}

private struct FramingRecipesControls: View {
    let model: EditorModel

    @State private var selectedID: UUID?
    @State private var namingID: UUID?
    @State private var name = ""
    @State private var isNaming = false
    @State private var namingFailure: FramingRecipes.Failure?
    @State private var operationFailure: FramingRecipes.Failure?
    @FocusState private var nameFocused: Bool

    private var selected: FramingRecipe? { model.framingRecipes.first { $0.id == selectedID } }

    var body: some View {
        let recipe = selected
        if !model.framingRecipes.isEmpty {
            Picker(
                String(localized: "Framing Recipe", table: "Editor"),
                selection: Binding(get: { selected?.id }, set: { selectedID = $0 })
            ) {
                Text("Choose a Recipe", tableName: "Editor").tag(nil as UUID?)
                ForEach(model.framingRecipes) { recipe in
                    Text(verbatim: recipe.name).tag(Optional(recipe.id))
                }
            }
            .accessibilityIdentifier("image.framingRecipe")

            ButtonRow {
                Button(String(localized: "Apply Recipe", table: "Editor")) {
                    guard let recipe else { return }
                    perform { () throws(FramingRecipes.Failure) in try model.applyFramingRecipe(recipe.id) }
                }
                .accessibilityIdentifier("image.applyFramingRecipe")
                Button(String(localized: "Rename Recipe…", table: "Editor")) {
                    guard let recipe else { return }
                    startNaming(recipe)
                }
                .accessibilityIdentifier("image.renameFramingRecipe")
                Button(String(localized: "Delete Recipe", table: "Editor")) {
                    guard let recipe else { return }
                    perform { () throws(FramingRecipes.Failure) in
                        try model.removeFramingRecipe(recipe.id)
                        selectedID = nil
                    }
                }
                .accessibilityIdentifier("image.deleteFramingRecipe")
            }
            .disabled(recipe == nil)
        }
        Button(String(localized: "Save Framing Recipe…", table: "Editor")) { startNaming(nil) }
            .accessibilityIdentifier("image.saveFramingRecipe")
            .sheet(isPresented: $isNaming) { nameForm }
        if let operationFailure {
            Text(message(operationFailure))
                .foregroundStyle(.red)
        }
    }

    private var nameForm: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.m) {
            TextField(String(localized: "Recipe Name", table: "Editor"), text: $name)
                .focused($nameFocused)
                .accessibilityIdentifier("framing.recipeName")
                .onChange(of: name) { _, _ in namingFailure = nil }
            if let namingFailure {
                Text(message(namingFailure))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("framing.recipeNameError")
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel", table: "Editor"), role: .cancel) { isNaming = false }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save", table: "Editor")) { saveName() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("framing.saveRecipeName")
            }
        }
        .padding()
        .frame(width: 340)
        .onAppear { nameFocused = true }
    }

    private func startNaming(_ recipe: FramingRecipe?) {
        namingID = recipe?.id
        name = recipe?.name ?? ""
        namingFailure = nil
        operationFailure = nil
        isNaming = true
    }

    private func saveName() {
        do throws(FramingRecipes.Failure) {
            if let namingID {
                try model.renameFramingRecipe(namingID, to: name)
            } else {
                selectedID = try model.saveFramingRecipe(named: name)
            }
            isNaming = false
        } catch {
            namingFailure = error
        }
    }

    private func perform(_ action: () throws(FramingRecipes.Failure) -> Void) {
        do {
            try action()
            operationFailure = nil
        } catch {
            operationFailure = error
        }
    }

    private func message(_ failure: FramingRecipes.Failure) -> String {
        switch failure {
        case .invalidName: String(localized: "Enter a name with at most 64 bytes and no line breaks.", table: "Editor")
        case .duplicateName: String(localized: "A recipe already uses that name.", table: "Editor")
        case .limitReached: String(localized: "Delete a recipe before saving another.", table: "Editor")
        case .invalidFraming: String(localized: "This framing cannot be saved as a recipe.", table: "Editor")
        case .unavailable: String(localized: "This recipe is no longer available.", table: "Editor")
        case .notSaved:
            String(
                localized: "Recipes cannot change here: a newer version of Recortia saved your settings.",
                table: "Editor")
        }
    }
}

/// The built-in backgrounds as one row of swatches; pressing one applies it.
private struct BackgroundSwatches: View {
    let model: EditorModel
    let current: Presentation.Background

    private static let names = [
        String(localized: "White", table: "Editor"), String(localized: "Silver", table: "Editor"),
        String(localized: "Graphite", table: "Editor"), String(localized: "Black", table: "Editor"),
        String(localized: "Blue", table: "Editor"), String(localized: "Green", table: "Editor"),
        String(localized: "Graphite Gradient", table: "Editor"), String(localized: "Sky Gradient", table: "Editor"),
        String(localized: "Sunset Gradient", table: "Editor"),
        String(localized: "Silver Radial Gradient", table: "Editor"),
    ]

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 20, maximum: 20), spacing: DesignTokens.Space.xs)],
            alignment: .leading, spacing: DesignTokens.Space.xs
        ) {
            ForEach(Array(Presentation.backgroundSwatches.enumerated()), id: \.offset) { index, background in
                let name = Self.names[index]
                let selected = background == current
                Button {
                    model.setBackground(background)
                } label: {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
                        .fill(Self.fill(background))
                        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.control).strokeBorder(.separator))
                        .frame(width: 16, height: 16)
                        .padding(2)
                        .overlay {
                            if selected {
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.control).strokeBorder(
                                    .primary, lineWidth: 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("image.swatch.\(index)")
                .accessibilityLabel(name)
                .accessibilityValue(selected ? String(localized: "Selected", table: "Editor") : "")
                .help(name)
            }
        }
    }

    private static func color(_ rgba: RGBA) -> Color { Color(cgColor: rgba.cgColor) }

    private static func fill(_ background: Presentation.Background) -> AnyShapeStyle {
        switch background {
        case .none:
            return AnyShapeStyle(Color.clear)
        case .solid(let rgba):
            return AnyShapeStyle(color(rgba))
        case .linearGradient(let from, let to, let angle):
            // The renderer's direction: angle in degrees, y down, through the middle.
            let dx = cos(angle * .pi / 180) / 2, dy = sin(angle * .pi / 180) / 2
            return AnyShapeStyle(
                LinearGradient(
                    colors: [color(from), color(to)], startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 - dy),
                    endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 + dy)))
        case .radialGradient(let center, let edge):
            return AnyShapeStyle(
                RadialGradient(colors: [color(center), color(edge)], center: .center, startRadius: 0, endRadius: 11))
        case .blurredCapture:
            return AnyShapeStyle(
                LinearGradient(
                    colors: [Color(nsColor: .controlAccentColor).opacity(0.45), Color.secondary.opacity(0.35)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
        case .image:
            return AnyShapeStyle(Color(nsColor: .controlAccentColor).opacity(0.35))
        }
    }
}

struct ImagesSection: View {
    let model: EditorModel
    let actions: any EditorWindowActions

    var body: some View {
        let layers = model.document.layers.count
        Section {
            ButtonRow {
                Button(String(localized: "Add Image…", table: "Editor")) { actions.addImageFromFile() }
                Button(String(localized: "Paste Image", table: "Editor")) { actions.pasteImageLayer() }
                    .help(String(localized: "Add the image on the clipboard as a new layer", table: "Editor"))
            }
            Button(String(localized: "Side by Side", table: "Editor")) { model.arrangeSideBySide() }
                .disabled(layers < 2)
                .help(String(localized: "Place all images in a row at the same height", table: "Editor"))
            Toggle(
                String(localized: "Compare transparency", table: "Editor"),
                isOn: Binding(
                    get: { model.isComparingTransparency }, set: { _ in model.toggleTransparencyComparison() })
            )
            .disabled(layers < 2)
            .help(String(localized: "Show the top image half-transparent over the others", table: "Editor"))
        } header: {
            Text(String(localized: "Images", table: "Editor"))
        }
    }
}

/// Rotate and flip the whole image (A-10); the Image menu has the same commands.
private struct ImageTransformButtons: View {
    let prefix: String
    let title: (ImageTransform) -> String
    let action: (ImageTransform) -> Void

    var body: some View {
        ForEach(ImageTransform.allCases, id: \.self) { transform in
            Button {
                action(transform)
            } label: {
                Label(title(transform), systemImage: transform.systemImage).labelStyle(.iconOnly)
            }
            .help(title(transform))
            .accessibilityIdentifier("\(prefix).\(transform.identifier)")
        }
    }
}

struct TransformSection: View {
    let model: EditorModel

    var body: some View {
        Section {
            HStack {
                ImageTransformButtons(prefix: "image", title: \.imageTitle) { model.transformImage($0) }
            }
            .disabled(!model.canTransformImage)
        } header: {
            Text(String(localized: "Rotate and Flip", table: "Editor"))
        }
    }
}

/// The selected image layer's rotate, flip and duplicate commands (A-10).
struct LayerTransformRow: View {
    let model: EditorModel

    var body: some View {
        HStack {
            ImageTransformButtons(prefix: "layer", title: \.layerTitle) { model.transformSelectedLayers($0) }
                .disabled(!model.canTransformLayers)
            Button(String(localized: "Duplicate", table: "Editor")) { model.duplicateSelection() }
                .accessibilityIdentifier("layer.duplicate")
                .disabled(!model.canArrangeSelection)
        }
    }
}

/// The crop tool's aspect preset (A-10).
struct CropSection: View {
    let model: EditorModel

    var body: some View {
        Section {
            Picker(
                String(localized: "Aspect Ratio", table: "Editor"),
                selection: Binding(get: { model.cropAspect }, set: { model.setCropAspect($0) })
            ) {
                ForEach(CropAspect.allCases, id: \.self) { aspect in
                    Text(verbatim: aspect.title).tag(aspect)
                }
            }
            .accessibilityIdentifier("crop.aspect")
            Button(String(localized: "Auto-Trim Margins", table: "Editor")) {
                _ = model.autoTrimCrop()
            }
            .disabled(!model.canTransformImage)
            .accessibilityIdentifier("crop.autoTrim")
        }
    }
}

// MARK: - Text and QR recognition

struct RecognitionSection: View {
    let model: EditorModel
    @Binding var mode: OCRTextMode?

    var body: some View {
        let selectedMode = mode ?? model.environment.settings.preferences.ocrTextMode
        Section {
            ButtonRow {
                Button(String(localized: "Recognize Text", table: "Editor")) {
                    Task.immediate { await model.recognizeText() }
                }
                .help(String(localized: "Recognize text on this device (inside the crop, if any)", table: "Editor"))
                Button(String(localized: "Scan QR Code", table: "Editor")) {
                    Task.immediate { await model.decodeQR() }
                }
            }
            .disabled(model.recognition == .running || model.qr == .running)
            if !model.unavailableRecognitionLanguages.isEmpty {
                Text(EditorStrings.unavailableLanguages(model.unavailableRecognitionLanguages))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if model.recognition == .running || model.qr == .running {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(String(localized: "Recognizing", table: "Editor"))
            }
            if let text = model.recognizedText(mode: selectedMode) {
                Picker(
                    String(localized: "Format", table: "Editor"),
                    selection: Binding(get: { selectedMode }, set: { mode = $0 })
                ) {
                    ForEach(OCRTextMode.allCases, id: \.self) { Text(EditorStrings.name($0)).tag($0) }
                }
                .accessibilityIdentifier("recognition.format")
                ScrollView {
                    Text(text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                .accessibilityLabel(String(localized: "Recognized text", table: "Editor"))
                ButtonRow {
                    Button(String(localized: "Copy Text", table: "Editor")) {
                        model.copyRecognizedText(mode: selectedMode)
                    }
                    .accessibilityIdentifier("recognition.copyText")
                    Button(String(localized: "Clear", table: "Editor")) { model.clearRecognition() }
                }
            }
            let payloads = model.qrPayloads
            if !payloads.isEmpty {
                EditorNoticeLabel(
                    text: String(
                        localized: "QR contents are untrusted. Recortia never opens them on its own.", table: "Editor"),
                    systemImage: "exclamationmark.triangle")
                ForEach(Array(payloads.enumerated()), id: \.offset) { index, payload in
                    VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                        Text(EditorStrings.payloadKind(payload.kind))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(payload.string ?? String(localized: "\(payload.bytes.count) bytes", table: "Editor"))
                            .lineLimit(3)
                            .textSelection(.enabled)
                        // The full link can be truncated above; the host it opens never is.
                        if case .webURL(let url) = payload.kind, let host = url.host(percentEncoded: true) {
                            Text(String(localized: "Opens \(host)", table: "Editor"))
                                .font(.callout.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            if payload.string != nil {
                                Button(String(localized: "Copy", table: "Editor")) { model.copyQRPayload(at: index) }
                            }
                            if model.canOpenQRPayload(at: index) {
                                Button(String(localized: "Open Link", table: "Editor")) {
                                    model.openQRPayload(payload, at: index)
                                }
                            }
                        }
                    }
                }
                Button(String(localized: "Clear", table: "Editor")) { model.clearQR() }
            }
        } header: {
            Text(String(localized: "Text & QR", table: "Editor"))
        }
    }
}
