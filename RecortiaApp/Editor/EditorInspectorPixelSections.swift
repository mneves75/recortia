import CoreGraphics
import Domain
import Features
import Imaging
import SwiftUI

// MARK: - Object

/// The selected object's own settings: an image's opacity and scale, an effect's strength, a
/// spotlight's dimming, a magnifier's source.
struct ObjectDetails: View {
    let model: EditorModel
    let itemID: EditorItemID

    var body: some View { details(for: itemID) }

    @ViewBuilder
    private func details(for itemID: EditorItemID) -> some View {
        let document = model.document
        switch itemID {
        case .layer(let id):
            if let layer = document.layers.first(where: { $0.id == id }) {
                UndoableSlider(
                    title: String(localized: "Opacity", table: "Editor"), value: layer.opacity, range: 0...1,
                    model: model, format: { EditorFormat.percent($0 * 100) }
                ) { model.setLayerOpacity($0, for: id) }
                UndoableSlider(
                    title: String(localized: "Scale", table: "Editor"), value: layer.placement.scale, range: 0.05...4,
                    model: model, format: { EditorFormat.percent($0 * 100) }
                ) { model.setLayerScale($0, for: id) }
                LayerTransformRow(model: model)
            }
        case .mask:
            // The redaction color is in the Redaction section, which shows for a selected redaction.
            EmptyView()
        case .obfuscation(let id):
            if let effect = document.obfuscations.first(where: { $0.id == id }) {
                switch effect.style {
                case .blur(let amount), .pixelate(let amount):
                    UndoableSlider(
                        title: String(localized: "Strength", table: "Editor"), value: amount, range: 1...64,
                        model: model
                    ) { model.setObfuscationAmount($0, for: id) }
                case .erase:
                    EmptyView()
                }
            }
        case .callout(let id):
            if let callout = document.callouts.first(where: { $0.id == id }) {
                switch callout.kind {
                case .spotlight(_, let dim):
                    UndoableSlider(
                        title: String(localized: "Dimming", table: "Editor"), value: dim, range: 0...1, model: model,
                        format: { EditorFormat.percent($0 * 100) }
                    ) { model.setSpotlightDim($0, for: id) }
                case .magnifier(let source, _):
                    Text(String(localized: "Magnified area", table: "Editor"))
                    FrameFields(frame: source, identifier: "magnifier.source") { model.setMagnifierSource($0, for: id) }
                }
            }
        case .annotation:
            EmptyView()
        }
    }
}

// MARK: - Pixel tools

struct PixelToolsSection: View {
    @Bindable var model: EditorModel

    var body: some View {
        let units =
            model.measurementPointScale == nil
            ? String(
                localized: "Values are image pixels. This image has no screen scale, so points are not shown.",
                table: "Editor")
            : String(localized: "Values are image pixels; points use the capture's screen scale.", table: "Editor")
        Section {
            if model.tool == .colorPicker {
                VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                    Text("Sample area", tableName: "Editor").accessibilityHidden(true)
                    Picker(selection: $model.colorSampleSize) {
                        Text("1×1 — Single pixel", tableName: "Editor").tag(PixelSampleSize.singlePixel)
                        Text("3×3 — Average", tableName: "Editor").tag(PixelSampleSize.threeByThree)
                        Text("5×5 — Average", tableName: "Editor").tag(PixelSampleSize.fiveByFive)
                    } label: {
                        Text("Sample area", tableName: "Editor")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("color-sample-size")
                    .help(
                        String(
                            localized: "Area picks average sRGB colors and alpha. Samples stop at image edges.",
                            table: "Editor")
                    )
                    .disabled(model.samplesDarkestPixel)
                }
                Toggle(String(localized: "Darkest Pixel", table: "Editor"), isOn: $model.samplesDarkestPixel)
                    .accessibilityIdentifier("color.samplesDarkest")
            }
            if model.tool == .ruler {
                RulerReadout(model: model, units: units)
            } else {
                PixelSampleReadout(model: model, units: units)
            }
        } header: {
            Text(String(localized: "Pixel tools", table: "Editor"))
        }
        if model.tool == .colorPicker, model.contrastText != nil || model.contrastBackground != nil {
            ContrastSection(model: model)
        }
    }
}

/// Isolates high-frequency `inspection` / `pickedColor` reads from the rest of `PixelToolsSection`.
private struct PixelSampleReadout: View {
    @Bindable var model: EditorModel
    let units: String

    var body: some View {
        let isPicker = model.tool == .colorPicker
        let sample = isPicker ? model.pickedColor : model.inspection
        if let sample {
            Group {
                LabeledContent(String(localized: "Pixel", table: "Editor")) {
                    Text(String(localized: "\(sample.x), \(sample.y)", table: "Editor")).monospacedDigit()
                }
                LabeledContent(String(localized: "Color (sRGB)", table: "Editor")) {
                    HStack(spacing: DesignTokens.Space.s) {
                        ColorChip(color: sample.color)
                        Text(sample.hex).monospaced().textSelection(.enabled)
                    }
                }
                LabeledContent(String(localized: "RGB", table: "Editor")) {
                    Text(sample.rgbText).monospacedDigit().textSelection(.enabled)
                }
                LabeledContent(String(localized: "Alpha", table: "Editor")) {
                    Text(verbatim: "\(sample.color.a)").monospacedDigit()
                }
            }
            .help(units)
            if isPicker {
                Picker(selection: $model.colorFormat) {
                    ForEach(ColorFormat.allCases, id: \.self) { format in
                        Text(verbatim: EditorStrings.name(format)).tag(format)
                    }
                } label: {
                    Text("Format", tableName: "Editor")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("color.format")
                ButtonRow {
                    Button(String(localized: "Copy", table: "Editor")) { model.copyPickedColor() }
                        .accessibilityIdentifier("color.copy")
                    Button(String(localized: "Use as Text", table: "Editor")) { model.usePickedColor(as: .text) }
                        .disabled(!sample.color.isOpaque)
                        .accessibilityIdentifier("color.useAsText")
                    Button(String(localized: "Use as Background", table: "Editor")) {
                        model.usePickedColor(as: .background)
                    }
                    .disabled(!sample.color.isOpaque)
                    .accessibilityIdentifier("color.useAsBackground")
                }
                if let text = model.pickedColorText {
                    Text(verbatim: text).monospaced().lineLimit(3...).textSelection(.enabled)
                        .accessibilityLabel(Text(verbatim: text))
                        .accessibilityIdentifier("color.formatted")
                }
            }
        } else {
            Text(
                isPicker
                    ? String(localized: "Click the image to sample a color.", table: "Editor")
                    : String(localized: "Move the pointer over the image.", table: "Editor")
            )
            .foregroundStyle(.secondary)
        }
    }
}

/// Isolates high-frequency `ruler` drag updates from the rest of `PixelToolsSection`.
private struct RulerReadout: View {
    let model: EditorModel
    let units: String

    var body: some View {
        if let ruler = model.ruler {
            Text(EditorFormat.measurement(ruler))
                .monospacedDigit()
                .textSelection(.enabled)
                .help(units)
            Button(String(localized: "Clear Ruler", table: "Editor")) { model.clearRuler() }
        } else {
            Text(String(localized: "Drag across the image to measure.", table: "Editor"))
                .foregroundStyle(.secondary)
        }
    }
}

/// The WCAG 2 contrast of two picked colors, with AA and AAA marks for normal and large text.
private struct ContrastSection: View {
    let model: EditorModel

    var body: some View {
        Section {
            slot(String(localized: "Text", table: "Editor"), model.contrastText, id: "color.contrast.text")
            slot(
                String(localized: "Background", table: "Editor"), model.contrastBackground,
                id: "color.contrast.background")
            if let contrast = model.contrast {
                LabeledContent(String(localized: "Contrast", table: "Editor")) {
                    Text(verbatim: contrast.shownRatio.formatted(.number.precision(.fractionLength(2))) + ":1")
                        .monospacedDigit()
                        .textSelection(.enabled)
                        .accessibilityIdentifier("color.contrast.ratio")
                }
                Grid(
                    alignment: .leading, horizontalSpacing: DesignTokens.Space.m, verticalSpacing: DesignTokens.Space.s
                ) {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Text("Normal", tableName: "Editor").foregroundStyle(.secondary)
                        Text("Large", tableName: "Editor").foregroundStyle(.secondary)
                    }
                    ForEach(ContrastRatio.Level.allCases, id: \.self) { level in
                        GridRow {
                            Text(verbatim: level == .aa ? "AA" : "AAA")
                            verdict(contrast, level, largeText: false)
                            verdict(contrast, level, largeText: true)
                        }
                    }
                }
            }
        } header: {
            Text(String(localized: "Contrast", table: "Editor"))
        }
    }

    private func slot(_ title: String, _ color: RGBA?, id: String) -> some View {
        LabeledContent(title) {
            if let color {
                HStack(spacing: DesignTokens.Space.s) {
                    ColorChip(color: color)
                    Text(verbatim: color.hex).monospaced().accessibilityIdentifier(id)
                }
            } else {
                Text(verbatim: "—").foregroundStyle(.secondary).accessibilityIdentifier(id)
            }
        }
    }

    /// A pass or fail mark that does not rely on color: the word and a distinct symbol.
    private func verdict(_ contrast: ContrastRatio, _ level: ContrastRatio.Level, largeText: Bool) -> some View {
        let passes = contrast.passes(level, largeText: largeText)
        return Label(
            passes ? String(localized: "Pass", table: "Editor") : String(localized: "Fail", table: "Editor"),
            systemImage: passes ? "checkmark.circle" : "xmark.circle"
        )
        .accessibilityIdentifier("color.contrast.\(level == .aa ? "aa" : "aaa").\(largeText ? "large" : "normal")")
    }
}

struct ColorChip: View {
    let color: RGBA

    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
            .fill(Color(cgColor: color.cgColor))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.control).stroke(.separator))
            .frame(width: 18, height: 14)
            .accessibilityHidden(true)
    }
}
