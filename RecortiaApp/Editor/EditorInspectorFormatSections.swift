import CoreGraphics
import Domain
import Features
import Imaging
import SwiftUI

// MARK: - Format

struct FormatTab: View {
    let model: EditorModel
    let coalescer: ChangeCoalescer

    var body: some View {
        let selection = model.selection
        let tool = model.tool
        let selectedAnnotations =
            selection.isEmpty ? [] : model.document.annotations.filter { selection.contains(.annotation($0.id)) }
        let single = single
        HeaderSection(
            model: model, title: headerTitle(single: single, selectionCount: selection.count, tool: tool),
            detailsID: single.flatMap(Self.detailsItemID))
        if (tool.usesStyle && tool != .select) || !selectedAnnotations.isEmpty {
            AppearanceSection(model: model, annotations: selectedAnnotations, coalescer: coalescer)
            ArrowCurveSection(model: model, annotations: selectedAnnotations)
            if tool == .freehand || tool == .highlighter {
                StrokeSmoothingSection(model: model)
            }
            if tool == .text || selectedAnnotations.contains(where: { if case .text = $0.kind { true } else { false } })
            {
                TextSection(model: model, annotations: selectedAnnotations, coalescer: coalescer)
            }
        }
        let masks = selection.isEmpty ? [] : model.document.masks.filter { selection.contains(.mask($0.id)) }
        if tool == .redact || !masks.isEmpty {
            RedactionSection(model: model, selectedMask: masks.first, coalescer: coalescer)
        }
        if [.loupe, .colorPicker, .ruler].contains(tool) {
            PixelToolsSection(model: model)
        }
        if tool == .crop {
            CropSection(model: model)
        }
        if let single, [.arrow, .line, .rectangle, .ellipse].contains(single.kind) {
            Section {
                Button(String(localized: "Add Note", table: "Editor")) {
                    _ = model.beginNoteForSelection()
                }
                .disabled(!model.canEditObjects)
                .accessibilityIdentifier("inspector.addNote")
            }
        }
        if let single {
            PositionSection(model: model, itemID: single.id, isImage: single.kind == .image)
        }
    }

    private var single: EditorListItem? {
        guard model.selection.count == 1, let id = model.selection.first else { return nil }
        return model.listItems.first { $0.id == id }
    }

    private func headerTitle(single: EditorListItem?, selectionCount: Int, tool: EditorTool) -> String {
        if let single {
            EditorStrings.label(single)
        } else if selectionCount > 0 {
            String(localized: "\(selectionCount) objects", table: "Editor")
        } else {
            EditorStrings.name(tool)
        }
    }

    private static func detailsItemID(for item: EditorListItem) -> EditorItemID? {
        switch item.id {
        case .layer, .obfuscation, .callout: item.id
        case .mask, .annotation: nil
        }
    }
}

/// The name of what the Format tab shows (one object, several, or the active tool), with the
/// selected object's own settings.
private struct HeaderSection: View {
    let model: EditorModel
    let title: String
    let detailsID: EditorItemID?

    var body: some View {
        Section {
            if let detailsID {
                ObjectDetails(model: model, itemID: detailsID)
            }
        } header: {
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("inspector.header")
        }
    }
}

/// Which style values the renderer reads for the kinds in play (`AnnotationRenderer.draw`,
/// `TextLayout.operation`): fill paints shapes, step discs and plain-text backgrounds; line width
/// strokes every shape, sizes step discs and outlines outlined text; text size is text only.
private struct StyleUse {
    var fill = false
    var lineWidth = false
    var textSize = false
    var contrastOutline = false

    init(annotations: [Annotation], tool: EditorTool, textAppearance: TextAppearance) {
        if annotations.isEmpty {
            add(tool: tool, textAppearance: textAppearance)
        } else {
            for annotation in annotations {
                switch annotation.kind {
                case .text(let text): add(tool: .text, textAppearance: text.resolvedAppearance)
                case .arrow: add(tool: .arrow, textAppearance: textAppearance)
                case .line: add(tool: .line, textAppearance: textAppearance)
                case .rectangle: add(tool: .rectangle, textAppearance: textAppearance)
                case .ellipse: add(tool: .ellipse, textAppearance: textAppearance)
                case .freehand: add(tool: .freehand, textAppearance: textAppearance)
                case .highlighter: add(tool: .highlighter, textAppearance: textAppearance)
                case .step: add(tool: .step, textAppearance: textAppearance)
                }
            }
        }
    }

    private mutating func add(tool: EditorTool, textAppearance: TextAppearance) {
        switch tool {
        case .text:
            textSize = true
            // Boxed text paints its background through the textBackground controls instead.
            if !textAppearance.isBoxed { fill = true }
            if textAppearance == .outlined { lineWidth = true }
        case .rectangle, .ellipse, .step:
            fill = true
            lineWidth = true
            contrastOutline = true
        case .arrow, .line, .freehand:
            lineWidth = true
            contrastOutline = true
        case .highlighter:
            lineWidth = true
        default:
            break
        }
    }
}

/// Color with the saved palette, Fill, Line width and Opacity.
private struct AppearanceSection: View {
    let model: EditorModel
    let annotations: [Annotation]
    let coalescer: ChangeCoalescer

    var body: some View {
        let style = model.style
        let use = StyleUse(annotations: annotations, tool: model.tool, textAppearance: style.textAppearance)
        let usesSteps =
            model.tool == .step || annotations.contains { if case .step = $0.kind { true } else { false } }
        Section {
            ColorPicker(
                String(localized: "Color", table: "Editor"),
                selection: colorBinding({ style.stroke }, { c in coalescer.run(model) { model.setStrokeColor(c) } }),
                supportsOpacity: false)
            SavedColorsRow(model: model)
            if use.fill {
                LabeledContent(String(localized: "Fill", table: "Editor")) {
                    HStack(spacing: DesignTokens.Space.s) {
                        Toggle(
                            String(localized: "Fill", table: "Editor"),
                            isOn: Binding(
                                get: { style.fill != nil },
                                set: { model.setFillColor($0 ? RGBA.white.withAlpha(255) : nil) })
                        )
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityIdentifier("style.fill")
                        ColorPicker(
                            String(localized: "Fill color", table: "Editor"),
                            selection: colorBinding(
                                { style.fill ?? .white }, { c in coalescer.run(model) { model.setFillColor(c) } })
                        )
                        .labelsHidden()
                        .disabled(style.fill == nil)
                        .accessibilityIdentifier("style.fillColor")
                    }
                }
            }
            if use.lineWidth {
                UndoableSlider(
                    title: String(localized: "Line width", table: "Editor"), identifier: "style.lineWidth",
                    value: style.lineWidth, range: EditorStyle.lineWidthRange, model: model
                ) { model.setLineWidth($0) }
            }
            if use.contrastOutline {
                let targetAnnotations = annotations.filter {
                    switch $0.kind {
                    case .arrow, .line, .rectangle, .ellipse, .freehand, .step: true
                    case .text, .highlighter: false
                    }
                }
                let isOn =
                    targetAnnotations.isEmpty
                    ? style.contrastOutline
                    : targetAnnotations.allSatisfy(\.style.hasContrastOutline)
                Toggle(
                    String(localized: "Contrast outline", table: "Editor"),
                    isOn: Binding(get: { isOn }, set: { model.setContrastOutline($0) })
                )
                .accessibilityIdentifier("style.contrastOutline")
            }
            UndoableSlider(
                title: String(localized: "Opacity", table: "Editor"), identifier: "style.opacity",
                value: style.opacity, range: EditorStyle.opacityRange, model: model,
                format: { EditorFormat.percent($0 * 100) }
            ) { model.setOpacity($0) }
            if usesSteps {
                Picker(
                    String(localized: "Step style", table: "Editor"),
                    selection: Binding(get: { style.stepStyle }, set: { model.setStepStyle($0) })
                ) {
                    ForEach(Annotation.StepStyle.allCases, id: \.self) { stepStyle in
                        Text(EditorStrings.name(stepStyle)).tag(stepStyle)
                    }
                }
                .accessibilityIdentifier("step.style")
                Stepper(
                    value: Binding(get: { style.stepStartNumber }, set: { model.setStepStartNumber($0) }),
                    in: 1...999
                ) {
                    Text(String(localized: "Start at: \(style.stepStartNumber)", table: "Editor"))
                }
                .accessibilityIdentifier("step.startNumber")
                Button(String(localized: "Renumber Steps", table: "Editor")) { model.renumberSteps() }
                    .help(String(localized: "Number steps sequentially in their stacking order", table: "Editor"))
            }
        } header: {
            Text(String(localized: "Appearance", table: "Editor"))
        }
    }
}

/// The saved colors as swatches, then "+" to save the current color. A swatch's context menu
/// removes it.
private struct SavedColorsRow: View {
    let model: EditorModel

    private var isUnavailable: Bool {
        if case .unsupportedSchema = model.environment.settings.loadIssue { return true }
        return model.isClosed
    }

    var body: some View {
        let current = model.style.stroke.withAlpha(255)
        VStack(alignment: .leading, spacing: DesignTokens.Space.s) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 24, maximum: 24), spacing: DesignTokens.Space.xs)],
                alignment: .leading, spacing: DesignTokens.Space.xs
            ) {
                ForEach(model.savedAnnotationColors, id: \.self) { color in
                    Swatch(
                        color: color, isSelected: color == current, apply: { model.applySavedColor(color) },
                        remove: { [weak model = model] in model?.removeSavedColor(color) }
                    )
                    .disabled(isUnavailable)
                }
                Button {
                    model.saveCurrentStrokeColor()
                } label: {
                    Label {
                        Text(String(localized: "Save Current Color", table: "Editor"))
                    } icon: {
                        Image(systemName: "plus").frame(width: 16, height: 16)
                    }
                    .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .frame(width: 24, height: 24)
                .accessibilityIdentifier("palette.save")
                .disabled(!model.canSaveStrokeColor)
                .help(String(localized: "Save Current Color", table: "Editor"))
            }
            if isUnavailable {
                Text(
                    String(
                        localized: "Saved colors are unavailable while newer preferences are protected.",
                        table: "Editor")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A saved color: pressing applies it; the context menu and the matching accessibility action
/// (VoiceOver's actions rotor) remove it.
private struct Swatch: View {
    let color: RGBA
    let isSelected: Bool
    let apply: () -> Void
    /// Holds nothing: SwiftUI never lets go of the actions of a context menu that was opened.
    let remove: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: apply) {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
                .fill(Color(cgColor: color.cgColor))
                .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.control).strokeBorder(.separator))
                .frame(width: 16, height: 16)
                .padding(DesignTokens.Space.xs)
                .overlay {
                    // The ring uses the label color, so it shows on any swatch color.
                    if isSelected {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.container).strokeBorder(
                            .primary, lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("palette.apply.\(color.hex.dropFirst())")
        .accessibilityLabel(color.hex)
        .accessibilityValue(isSelected ? String(localized: "Selected", table: "Editor") : "")
        .accessibilityAction(named: Text(String(localized: "Remove Saved Color", table: "Editor"))) {
            if isEnabled { remove() }
        }
        .help(color.hex)
        .contextMenu {
            Button(String(localized: "Remove Saved Color", table: "Editor"), action: remove)
        }
    }
}

/// One of several choices: a tile with a border that thickens and takes the accent when chosen.
private struct ChoiceButtonStyle: ButtonStyle {
    let isSelected: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.container)
        configuration.label
            .frame(maxWidth: .infinity, minHeight: 24)
            .padding(.horizontal, DesignTokens.Space.s)
            .background(
                shape.fill(isSelected ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                shape.strokeBorder(
                    isSelected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isSelected ? 2 : 1)
            )
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.7 : isEnabled ? 1 : 0.45)
    }
}

private struct ArrowCurveSection: View {
    let model: EditorModel
    let annotations: [Annotation]

    private var selectedStates: [Bool] {
        annotations.compactMap { annotation in
            guard case .arrow(_, _, let control, _) = annotation.kind else { return nil }
            return control != nil
        }
    }

    var body: some View {
        let states = selectedStates
        if model.tool == .arrow || !states.isEmpty {
            let state: Bool? =
                if states.isEmpty { model.style.curvedArrows } else if states.allSatisfy({ $0 == states[0] }) {
                    states[0]
                } else { nil }
            Section {
                HStack(spacing: DesignTokens.Space.s) {
                    choice(false, state: state)
                    choice(true, state: state)
                }
                if state == nil {
                    Text("Mixed arrow shapes", tableName: "Editor")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("arrow.mixed")
                }
                let head = model.arrowHeadState
                HStack(spacing: DesignTokens.Space.s) {
                    ForEach(Annotation.ArrowHead.allCases, id: \.self) { choice($0, state: head) }
                }
                if head == nil {
                    Text("Mixed arrowheads", tableName: "Editor")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("arrow.head.mixed")
                }
                Group {
                    if model.style.curvedArrows {
                        Text("New arrows: Curved", tableName: "Editor")
                    } else {
                        Text("New arrows: Straight", tableName: "Editor")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("arrow.futureDefault")
                if let bend = model.selectedArrowBend {
                    ArrowBendFields(point: bend) { model.setArrowBend($0) }
                        .id(model.selection)
                }
            } header: {
                Text("Arrow", tableName: "Editor")
            }
            .disabled(!model.canSetArrowCurve)
            .help(
                model.canSetArrowCurve
                    ? String(localized: "Applies to selected arrows and new arrows in this editor.", table: "Editor")
                    : String(localized: "Finish editing text before changing the arrow.", table: "Editor"))
        }
    }

    private func choice(_ curved: Bool, state: Bool?) -> some View {
        let title =
            curved
            ? LocalizedStringResource("Curved", table: "Editor")
            : LocalizedStringResource("Straight", table: "Editor")
        let isSelected = state == curved
        return Button {
            model.setArrowCurved(curved)
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: curved ? "arrow.turn.up.right" : "arrow.up.right")
            }
        }
        .buttonStyle(ChoiceButtonStyle(isSelected: isSelected))
        .accessibilityIdentifier(curved ? "arrow.curved" : "arrow.straight")
        .accessibilityLabel(Text(title))
        .accessibilityValue(isSelected ? String(localized: "Selected", table: "Editor") : "")
    }

    private func choice(_ head: Annotation.ArrowHead, state: Annotation.ArrowHead?) -> some View {
        let (title, symbol): (String, String) =
            switch head {
            case .filled: (String(localized: "Filled Head", table: "Editor"), "arrowtriangle.right.fill")
            case .open: (String(localized: "Open Head", table: "Editor"), "chevron.right")
            case .plain: (String(localized: "No Head", table: "Editor"), "minus")
            case .double: (String(localized: "Double Head", table: "Editor"), "arrow.left.and.right")
            }
        let isSelected = state == head
        return Button {
            model.setArrowHead(head)
        } label: {
            Image(systemName: symbol)
        }
        .buttonStyle(ChoiceButtonStyle(isSelected: isSelected))
        .help(title)
        .accessibilityIdentifier("arrow.head.\(head.rawValue)")
        .accessibilityLabel(Text(title))
        .accessibilityValue(isSelected ? String(localized: "Selected", table: "Editor") : "")
    }
}

/// Smoothing for strokes the freehand and highlighter tools draw next; drawn strokes keep theirs.
private struct StrokeSmoothingSection: View {
    let model: EditorModel

    var body: some View {
        Section {
            Toggle(
                String(localized: "Smooth", table: "Editor"),
                isOn: Binding(get: { model.style.smoothsStrokes }, set: { model.setStrokeSmoothing($0) })
            )
            .toggleStyle(.switch)
            .help(String(localized: "Applies to new strokes.", table: "Editor"))
            .accessibilityIdentifier("stroke.smooth")
            if model.tool == .highlighter {
                Toggle(
                    String(localized: "Snap to Text", table: "Editor"),
                    isOn: Binding(
                        get: { model.style.snapsHighlighterToText }, set: { model.setSnapsHighlighterToText($0) })
                )
                .toggleStyle(.switch)
                .help(String(localized: "Align new highlights to recognized text lines.", table: "Editor"))
                .accessibilityIdentifier("highlighter.snapToText")
            }
        }
    }
}

private struct ArrowBendFields: View {
    let point: Point<DocumentSpace>
    let onCommit: (Point<DocumentSpace>) -> Bool
    @State private var x = 0.0
    @State private var y = 0.0

    var body: some View {
        Group {
            TextField(value: $x, format: .number.precision(.fractionLength(0...2))) {
                Text("Bend X", tableName: "Editor")
            }
            .accessibilityIdentifier("arrow.bendX")
            TextField(value: $y, format: .number.precision(.fractionLength(0...2))) {
                Text("Bend Y", tableName: "Editor")
            }
            .accessibilityIdentifier("arrow.bendY")
        }
        .monospacedDigit()
        .help(String(localized: "Document pixels. Press Return to apply.", table: "Editor"))
        .onSubmit(commit)
        .onAppear(perform: load)
        .onChange(of: point) { load() }
    }

    private func load() {
        x = point.x
        y = point.y
    }

    private func commit() {
        if !onCommit(Point(x: x, y: y)) { load() }
    }
}

/// The font design that `TextAppearance` combines with a decoration.
private enum TextFontChoice: CaseIterable, Hashable {
    case system, rounded, monospaced

    var title: String {
        switch self {
        case .system: String(localized: "System", table: "Editor")
        case .rounded: String(localized: "Rounded", table: "Editor")
        case .monospaced: String(localized: "Monospaced", table: "Editor")
        }
    }
}

/// The decoration that `TextAppearance` combines with a font. Outlined text exists only in the
/// system font, so choosing Outline also chooses System.
private enum TextStyleChoice: CaseIterable, Hashable {
    case plain, outline, box

    var title: String {
        switch self {
        case .plain: String(localized: "Plain", table: "Editor")
        case .outline: String(localized: "Outline", table: "Editor")
        case .box: String(localized: "Box", table: "Editor")
        }
    }
}

extension TextAppearance {
    fileprivate var font: TextFontChoice {
        switch self {
        case .standard, .outlined, .boxed: .system
        case .rounded, .roundedBoxed: .rounded
        case .monospaced, .monospacedBoxed: .monospaced
        }
    }

    fileprivate var styleChoice: TextStyleChoice {
        switch self {
        case .standard, .rounded, .monospaced: .plain
        case .outlined: .outline
        case .boxed, .roundedBoxed, .monospacedBoxed: .box
        }
    }

    fileprivate init(font: TextFontChoice, style: TextStyleChoice) {
        switch (font, style) {
        case (_, .outline): self = .outlined
        case (.system, .plain): self = .standard
        case (.system, .box): self = .boxed
        case (.rounded, .plain): self = .rounded
        case (.rounded, .box): self = .roundedBoxed
        case (.monospaced, .plain): self = .monospaced
        case (.monospaced, .box): self = .monospacedBoxed
        }
    }
}

/// Font, Style and Size for text, and the box background while a Box style is chosen.
private struct TextSection: View {
    let model: EditorModel
    let annotations: [Annotation]
    let coalescer: ChangeCoalescer

    var body: some View {
        let appearance = model.style.textAppearance
        let canSet = model.canSetTextAppearance
        let refusal = String(localized: "Finish editing text before changing its style.", table: "Editor")
        Section {
            Picker(
                String(localized: "Font", table: "Editor"),
                selection: Binding(
                    get: { appearance.font },
                    set: { font in
                        // Outline has no rounded or monospaced form, so another font returns to Plain.
                        let current = model.style.textAppearance.styleChoice
                        let style = current == .outline && font != .system ? .plain : current
                        model.setTextAppearance(TextAppearance(font: font, style: style))
                    })
            ) {
                ForEach(TextFontChoice.allCases, id: \.self) { font in
                    Text(font.title).tag(font)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("text.font")
            .disabled(!canSet)
            .help(canSet ? String(localized: "Font", table: "Editor") : refusal)
            Picker(
                String(localized: "Style", table: "Editor"),
                selection: Binding(
                    get: { appearance.styleChoice },
                    set: { model.setTextAppearance(TextAppearance(font: model.style.textAppearance.font, style: $0)) })
            ) {
                ForEach(TextStyleChoice.allCases, id: \.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("text.style")
            .disabled(!canSet)
            .help(canSet ? String(localized: "Style", table: "Editor") : refusal)
            TextSizeField(model: model)
            if appearance.isBoxed || annotations.contains(where: Self.isBoxed) {
                BoxBackgroundRows(model: model, annotations: annotations, coalescer: coalescer)
            }
        } header: {
            Text(String(localized: "Text", table: "Editor"))
        }
    }

    static func isBoxed(_ annotation: Annotation) -> Bool {
        guard case .text(let text) = annotation.kind else { return false }
        return text.resolvedAppearance.isBoxed
    }
}

/// Text size as a number field with a stepper; Return or the stepper applies it.
private struct TextSizeField: View {
    let model: EditorModel
    @State private var size = 0.0

    var body: some View {
        let current = model.style.fontSize
        LabeledContent(String(localized: "Size", table: "Editor")) {
            HStack(spacing: DesignTokens.Space.xs) {
                TextField(
                    String(localized: "Size", table: "Editor"), value: $size,
                    format: .number.precision(.fractionLength(0...1))
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
                .onSubmit(commit)
                .accessibilityIdentifier("style.textSizeField")
                Stepper(
                    value: Binding(get: { current }, set: { model.setFontSize($0) }),
                    in: EditorStyle.fontSizeRange, step: 2
                ) {
                    Text(String(localized: "Size", table: "Editor"))
                }
                .labelsHidden()
                .accessibilityValue(String(localized: "\(EditorFormat.number(current)) px", table: "Editor"))
                .accessibilityIdentifier("style.textSize")
            }
        }
        .onAppear { size = current }
        .onChange(of: current) { size = current }
    }

    private func commit() {
        guard size.isFinite else {
            size = model.style.fontSize
            return
        }
        let range = EditorStyle.fontSizeRange
        model.setFontSize(min(max(size, range.lowerBound), range.upperBound))
        size = model.style.fontSize
    }
}

/// The box background of boxed text: its color, a mixed-fill note, and Reset. Reset stays
/// available while a selected boxed text has an explicit fill, whatever the default for new text.
private struct BoxBackgroundRows: View {
    let model: EditorModel
    let annotations: [Annotation]
    let coalescer: ChangeCoalescer

    var body: some View {
        let style = model.style
        let boxedText = annotations.filter(TextSection.isBoxed)
        let backgroundColor = if let first = boxedText.first { first.style.fill } else { style.textBackgroundColor }
        let canResetBackground = style.textBackgroundColor != nil || boxedText.contains { $0.style.fill != nil }
        ColorPicker(
            String(localized: "Background color", table: "Editor"),
            selection: colorBinding(
                { backgroundColor ?? .white },
                { c in coalescer.run(model) { model.setTextBackgroundColor(c) } })
        )
        .accessibilityIdentifier("textBackground.color")
        .disabled(!model.canSetTextAppearance)
        .help(
            String(localized: "Reset restores white. A transparent color keeps the background clear.", table: "Editor"))
        if boxedText.contains(where: { $0.style.fill != backgroundColor }) {
            Text(String(localized: "Mixed backgrounds", table: "Editor"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("textBackground.mixed")
        }
        Button(String(localized: "Reset Background", table: "Editor")) {
            model.setTextBackgroundColor(nil)
        }
        .accessibilityIdentifier("textBackground.reset")
        .disabled(!model.canSetTextAppearance || !canResetBackground)
    }
}

/// X, Y, Width and Height under a header button that shows or hides them. It starts collapsed and
/// keeps its state this session. The header reports Expanded or Collapsed as its accessibility value:
/// SwiftUI's disclosure triangle ignored accessibility Press inside this Form.
private struct PositionSection: View {
    let model: EditorModel
    let itemID: EditorItemID
    let isImage: Bool
    @Bindable private var state = InspectorSessionState.shared

    var body: some View {
        Section {
            InspectorDisclosureButton(
                title: String(localized: "Position and Size", table: "Editor"), expanded: $state.showsPositionAndSize
            )
            .accessibilityIdentifier("inspector.positionAndSize")
            if state.showsPositionAndSize, let frame = model.frame(of: itemID) {
                FrameFields(frame: frame, identifier: "frame", preservesAspectRatio: isImage) {
                    model.setFrame($0, for: itemID)
                }
            }
        }
    }
}

struct InspectorDisclosureButton: View {
    let title: String
    @Binding var expanded: Bool

    var body: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                Text(title)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityValue(
            Text(
                expanded
                    ? String(localized: "Expanded", table: "Editor")
                    : String(localized: "Collapsed", table: "Editor"))
        )
    }
}

private struct RedactionSection: View {
    let model: EditorModel
    let selectedMask: SecureMask?
    let coalescer: ChangeCoalescer

    var body: some View {
        Section {
            ColorPicker(
                String(localized: "Redaction color", table: "Editor"),
                selection: colorBinding(
                    { selectedMask?.fill ?? model.redactionFill },
                    { c in coalescer.run(model) { model.setRedactionFill(c) } }),
                supportsOpacity: false
            )
            .accessibilityIdentifier("redaction.color")
            if model.tool == .redact {
                Toggle(
                    String(localized: "Text Only", table: "Editor"),
                    isOn: Binding(get: { model.redactsTextOnly }, set: { model.setRedactsTextOnly($0) })
                )
                .accessibilityIdentifier("redaction.textOnly")
            }
            // A required disclosure (ACCEPTANCE_TESTS RED): what redaction changes, and what it does not.
            EditorNoticeLabel(
                text: String(
                    localized:
                        "Covered pixels are replaced in every export. Other copies and earlier exports are not changed.",
                    table: "Editor"),
                systemImage: "checkmark.shield")
        } header: {
            Text(String(localized: "Redaction", table: "Editor"))
        }
    }
}
