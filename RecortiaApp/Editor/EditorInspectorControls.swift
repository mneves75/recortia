import CoreGraphics
import Domain
import Features
import Imaging
import SwiftUI

// MARK: - Shared controls

/// Groups rapid changes (color panel drags) into one undo step: the group ends after a pause.
final class ChangeCoalescer {
    private var pending: Task<Void, Never>?

    func run(_ model: EditorModel, _ apply: () -> Void) {
        let changeID = model.beginContinuousChange()
        apply()
        pending?.cancel()
        pending = Task { [weak model] in
            do {
                try await Task.sleep(for: .milliseconds(700))
            } catch {
                return
            }
            model?.endContinuousChange(changeID)
        }
    }
}

func colorBinding(
    _ get: @escaping @MainActor @Sendable () -> RGBA, _ set: @escaping @MainActor @Sendable (RGBA) -> Void
) -> Binding<CGColor> {
    Binding(get: { get().cgColor }, set: { if let color = RGBA(cgColor: $0) { set(color) } })
}

/// A row of buttons that wraps into a column when the localized titles do not fit.
struct ButtonRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { content }
            VStack(alignment: .leading) { content }
        }
    }
}

/// A slider whose drag is one undo step.
struct UndoableSlider: View {
    let title: String
    var identifier: String?
    let value: Double
    let range: ClosedRange<Double>
    let model: EditorModel
    var format: (Double) -> String = { EditorFormat.number($0) }
    let onChange: @MainActor @Sendable (Double) -> Void
    @State private var changeID: UUID?

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(
                    value: Binding(get: { value }, set: onChange), in: range,
                    onEditingChanged: { editing in
                        if editing {
                            model.endContinuousChange()
                            changeID = model.beginContinuousChange()
                        } else if let changeID {
                            model.endContinuousChange(changeID)
                            self.changeID = nil
                        }
                    }
                ) {
                    Text(title)
                }
                .labelsHidden()
                .accessibilityIdentifier(identifier ?? "")
                Text(format(value))
                    .monospacedDigit()
                    .frame(minWidth: 36, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityValue(format(value))
    }
}

/// X, Y, width and height in a 2×2 grid of labelled fields, committed on Return.
struct FrameFields: View {
    let frame: Rect<DocumentSpace>
    let identifier: String
    var preservesAspectRatio = false
    let onCommit: (Rect<DocumentSpace>) -> Void
    @State private var x = 0.0
    @State private var y = 0.0
    @State private var width = 0.0
    @State private var height = 0.0

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: DesignTokens.Space.s, verticalSpacing: DesignTokens.Space.s) {
            GridRow {
                field(String(localized: "X", table: "Editor"), "x", $x)
                field(String(localized: "Y", table: "Editor"), "y", $y)
            }
            GridRow {
                field(String(localized: "Width", table: "Editor"), "width", $width)
                field(String(localized: "Height", table: "Editor"), "height", $height)
            }
        }
        .onAppear(perform: load)
        .onChange(of: frame) { load() }
    }

    @ViewBuilder
    private func field(_ title: String, _ name: String, _ value: Binding<Double>) -> some View {
        Text(title)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
            .accessibilityHidden(true)
        TextField(title, value: value, format: .number.precision(.fractionLength(0...2)))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .monospacedDigit()
            .onSubmit(commit)
            .help(String(localized: "Document pixels. Press Return to apply.", table: "Editor"))
            .accessibilityIdentifier("\(identifier).\(name)")
    }

    private func load() {
        x = frame.minX
        y = frame.minY
        width = frame.width
        height = frame.height
    }

    private func commit() {
        var committedWidth = width
        var committedHeight = height
        if preservesAspectRatio, frame.width > 0, frame.height > 0 {
            if height != frame.height, width == frame.width {
                committedWidth = height * frame.width / frame.height
            } else {
                committedHeight = width * frame.height / frame.width
            }
        }
        onCommit(Rect(x: x, y: y, width: committedWidth, height: committedHeight))
        load()
    }
}
