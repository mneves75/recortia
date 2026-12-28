import AppKit
import Domain
import Features
import SwiftUI

/// The editor's canvas column: an optional partial-capture notice, the canvas and the status bar.
/// The object list and the inspector are the window's split items around it (`EditorWindowController`);
/// its tools and actions are bridged into the window's own toolbar (`EditorToolbarContent`).
struct EditorRootView: View {
    let model: EditorModel
    let canvas: EditorCanvasView
    let actions: any EditorWindowActions
    let panes: EditorPanes
    var noticePresentation = EditorNoticePresentation()

    var body: some View {
        VStack(spacing: 0) {
            // A partial scroll result is a tall image fitted by height, so its banner takes its own
            // row instead of floating over the document's top edge.
            PartialScrollBanner(model: model)
            ZStack(alignment: .bottom) {
                CanvasHost(canvas: canvas)
                    .frame(minWidth: 320, minHeight: 240)
                    .accessibilityElement(children: .contain)
                EditorStatusBar(model: model, panes: panes, presentation: noticePresentation)
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .toolbar { EditorToolbarContent(model: model, actions: actions) }
    }
}

private struct PartialScrollBanner: View {
    let model: EditorModel

    var body: some View {
        if let reason = model.partialScrollCaptureReason {
            EditorNoticeLabel(
                text: String(localized: "Partial result. \(ScrollReviewView.describe(reason))"),
                systemImage: "exclamationmark.triangle"
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Space.m)
            .padding(.vertical, DesignTokens.Space.s)
        }
    }
}

/// The editor's one notice style (`noticeStyle`): a symbol and text. Required text is never
/// capped; it wraps instead.
struct EditorNoticeLabel: View {
    let text: String
    let systemImage: String
    var styled = true

    var body: some View {
        let label = Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage).accessibilityHidden(true)
        }
        .font(.callout)
        if styled {
            label.noticeStyle()
        } else {
            label
        }
    }
}

/// The cosmetic-effect warning (FR-06): pinned above the inspector's tabs, and in the status bar
/// while the inspector is collapsed.
struct CosmeticWarning: View {
    var identifier = "redaction.cosmeticWarning"

    var body: some View {
        EditorNoticeLabel(
            text: String(
                localized: "Cosmetic, not secure: text can remain recoverable. Use Redact for private information.",
                table: "Editor"),
            systemImage: "exclamationmark.triangle"
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

extension EditorModel {
    /// Blur or Pixelate is the active tool or among the selection.
    var showsCosmeticWarning: Bool {
        tool.isCosmeticObfuscation || selection.contains { if case .obfuscation = $0 { true } else { false } }
    }
}

/// How an editor presents notices: how long a notice that needs no action stays, and how each
/// notice reaches VoiceOver. Injected per editor window; the E2E runner records announcements and
/// shortens the delay instead of changing shared state.
@MainActor
struct EditorNoticePresentation {
    var autoDismissDelay: Duration = .seconds(8)
    var announce: @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    var waitToDismiss: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// Failures, and notices that carry a link or ask the person to act, stay until dismissed.
    /// Only success and passive information dismisses itself.
    static func persists(_ notice: EditorNotice) -> Bool {
        switch notice {
        case .copyFailed, .recognitionFailed, .linkNotAllowed, .previewFailed, .redactionRefused, .importFailed,
            .pinFailed, .noPreferredFolder, .arrowGeometryRefused, .automaticExportFailed, .sensitiveTextMasked,
            .maskingFailed:
            true
        case .textRedactionInProgress, .textLinesCovered, .textRedactionKeptArea: false
        case .exported(let outcome): persists(outcome)
        case .noTextFound, .recognitionLanguagesUnavailable, .textCopied, .recognitionDiscarded,
            .recognitionInvalidated, .noQRCodeFound, .payloadCopied, .colorCopied, .previewNotReady, .pinned,
            .pinsInvalidated, .undoHistoryTrimmed, .maskingInProgress, .coverUnfinished, .autoTrimNoChange:
            false
        }
    }

    /// Failures and refusals show a warning symbol; everything else shows the information symbol.
    static func isProblem(_ notice: EditorNotice) -> Bool {
        switch notice {
        case .copyFailed, .recognitionFailed, .linkNotAllowed, .previewFailed, .redactionRefused, .maskingFailed,
            .importFailed, .pinFailed, .noPreferredFolder, .arrowGeometryRefused, .automaticExportFailed:
            true
        case .exported(.failed), .exported(.alreadyCompleted(.failed)): true
        default: false
        }
    }

    private static func persists(_ outcome: ExportOutcome) -> Bool {
        switch outcome {
        case .failed, .uploaded: true
        case .alreadyCompleted(let completed): persists(completed)
        case .copied, .printed, .saved, .dragged, .canceled, .rejectedBusy: false
        }
    }
}

/// Hosts the AppKit canvas created by the window controller.
private struct CanvasHost: NSViewRepresentable {
    let canvas: EditorCanvasView

    func makeNSView(context: Context) -> EditorCanvasView { canvas }

    func updateNSView(_ nsView: EditorCanvasView, context: Context) {}
}

// MARK: - Tool bar

/// The window toolbar: the tools in their order (Select, Hand, Crop, drawing tools, Redact,
/// Effects, Measure), Undo·Redo, then Copy·Save·Pin·Drag at the trailing edge. The system draws
/// the group capsules; fixed spacers between every group pushed Pin and Drag into the overflow
/// menu at the minimum content width (980 pt), where every item must stay visible.
struct EditorToolbarContent: ToolbarContent {
    let model: EditorModel
    let actions: any EditorWindowActions

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            tools(EditorTool.toolbarTools)
            ToolMenu(group: .effects, model: model, actions: actions)
            ToolMenu(group: .measure, model: model, actions: actions)
        }
        ToolbarSpacer(.fixed, placement: .navigation)
        ToolbarItemGroup(placement: .navigation) {
            UndoRedoButtons(model: model)
        }
        ToolbarSpacer(.flexible)
        ToolbarItemGroup(placement: .primaryAction) {
            CopySaveButtons(model: model, actions: actions)
            PinDragButtons(model: model, actions: actions)
        }
    }

    private func tools(_ tools: [EditorTool]) -> some View {
        ForEach(tools, id: \.self) { tool in
            ToolButton(tool: tool, model: model, actions: actions)
        }
    }
}

private struct UndoRedoButtons: View {
    let model: EditorModel

    var body: some View {
        Button {
            model.undo()
        } label: {
            Label(String(localized: "Undo", table: "Editor"), systemImage: "arrow.uturn.backward")
        }
        .help(String(localized: "Undo (⌘Z)", table: "Editor"))
        .disabled(!model.canUndo)
        .accessibilityIdentifier("toolbar.undo")
        Button {
            model.redo()
        } label: {
            Label(String(localized: "Redo", table: "Editor"), systemImage: "arrow.uturn.forward")
        }
        .help(String(localized: "Redo (⇧⌘Z)", table: "Editor"))
        .disabled(!model.canRedo)
        .accessibilityIdentifier("toolbar.redo")
    }
}

private struct ToolButton: View {
    let tool: EditorTool
    let model: EditorModel
    let actions: any EditorWindowActions

    var body: some View {
        let isSelected = model.tool == tool
        Toggle(
            isOn: Binding(
                get: { isSelected },
                set: { on in
                    guard on else { return }
                    select()
                })
        ) {
            Label(EditorStrings.name(tool), systemImage: EditorStrings.symbol(tool))
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help(EditorStrings.help(tool))
        // In a bridged toolbar a Toggle reports its on/off state as its value, hiding the
        // "Selected tool" value; a button representation keeps the name, value and Press.
        .accessibilityRepresentation {
            Button(EditorStrings.name(tool)) { select() }
                .accessibilityValue(isSelected ? String(localized: "Selected tool", table: "Editor") : "")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .accessibilityIdentifier("tool.\(tool.rawValue)")
    }

    private func select() {
        actions.commitPendingText()
        model.selectTool(tool)
    }
}

/// Tools that share one toolbar menu button; the Tools menu gives each its own section.
enum ToolMenuGroup: CaseIterable {
    case effects, measure

    var tools: [EditorTool] {
        switch self {
        case .effects: [.blur, .pixelate, .erase, .spotlight, .magnifier]
        case .measure: [.loupe, .ruler, .colorPicker]
        }
    }

    var name: String {
        switch self {
        case .effects: String(localized: "Effects", table: "Editor")
        case .measure: String(localized: "Measure", table: "Editor")
        }
    }

    var symbol: String {
        switch self {
        case .effects: "camera.filters"
        case .measure: "level"
        }
    }

    var help: String {
        switch self {
        case .effects: String(localized: "Effects: blur, pixelate, erase, spotlight and magnifier", table: "Editor")
        case .measure: String(localized: "Measure: loupe, ruler and color picker", table: "Editor")
        }
    }

    var identifier: String {
        switch self {
        case .effects: "toolMenu.effects"
        case .measure: "toolMenu.measure"
        }
    }
}

/// A menu of tools. While one of them is active the button shows that tool and reads as the
/// selected tool; otherwise it shows the group.
private struct ToolMenu: View {
    let group: ToolMenuGroup
    let model: EditorModel
    let actions: any EditorWindowActions

    var body: some View {
        let active = group.tools.first { $0 == model.tool }
        Menu {
            ForEach(group.tools, id: \.self) { tool in
                Toggle(
                    isOn: Binding(
                        get: { model.tool == tool },
                        set: { on in
                            guard on else { return }
                            actions.commitPendingText()
                            model.selectTool(tool)
                        })
                ) {
                    Label(EditorStrings.name(tool), systemImage: EditorStrings.symbol(tool))
                }
                .help(EditorStrings.help(tool))
            }
        } label: {
            // A bridged toolbar menu exposes its Label text as its accessible name, so the text
            // names the group and, while one of its tools is active, that tool.
            Label {
                Text(active.map { "\(group.name), \(EditorStrings.name($0))" } ?? group.name)
            } icon: {
                Image(systemName: active.map(EditorStrings.symbol) ?? group.symbol)
                    .foregroundStyle(active == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.accentColor))
            }
        }
        // The active tool's help carries its single-key shortcut; otherwise the group's.
        .help(active.map(EditorStrings.help) ?? group.help)
        .accessibilityValue(active == nil ? "" : String(localized: "Selected tool", table: "Editor"))
        .accessibilityIdentifier(group.identifier)
    }
}

private struct CopySaveButtons: View {
    let model: EditorModel
    let actions: any EditorWindowActions

    var body: some View {
        Button {
            actions.copyImage()
        } label: {
            Label(String(localized: "Copy", table: "Editor"), systemImage: "doc.on.doc")
        }
        .help(String(localized: "Copy the image as PNG (⌘C)", table: "Editor"))
        .disabled(!model.canStartExport)
        .accessibilityIdentifier("toolbar.copy")
        Menu {
            Button(String(localized: "Save…", table: "Editor")) { actions.saveImage() }
            Button(String(localized: "Save to Preferred Folder", table: "Editor")) {
                actions.saveToPreferredFolder()
            }
        } label: {
            Label(String(localized: "Save", table: "Editor"), systemImage: "square.and.arrow.down")
        } primaryAction: {
            actions.saveImage()
        }
        .accessibilityLabel(Text("Save", tableName: "Editor"))
        .help(String(localized: "Save the image (⌘S)", table: "Editor"))
        .disabled(!model.canStartExport)
        .accessibilityIdentifier("toolbar.save")
    }
}

private struct PinDragButtons: View {
    let model: EditorModel
    let actions: any EditorWindowActions

    var body: some View {
        Button {
            actions.pin()
        } label: {
            Label(String(localized: "Pin", table: "Editor"), systemImage: "pin")
        }
        .help(String(localized: "Pin the image in a floating window", table: "Editor"))
        .disabled(!model.canPin)
        .accessibilityIdentifier("toolbar.pin")
        Button {
            actions.dragOut()
        } label: {
            Label(String(localized: "Drag Out", table: "Editor"), systemImage: "hand.draw")
        }
        .help(String(localized: "Prepare the image for dragging into another app", table: "Editor"))
        .disabled(!model.canStartExport)
        .accessibilityIdentifier("toolbar.dragOut")
    }
}

// MARK: - Status bar

struct EditorStatusBar: View {
    let model: EditorModel
    let panes: EditorPanes
    var presentation = EditorNoticePresentation()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Height the floating status strip reserves over the canvas's bottom edge, two-line notice
    /// and bottom gap included (`editor-zoom` measures it); fit, 100 % and zoom centre the
    /// document above it (`EditorModel.fitBottomInset`).
    static let reservedHeight: CGFloat = 64

    var body: some View {
        let noticeSerial = model.noticeSerial
        // A message that would grow over the picture beside the size and the zoom takes their place.
        ViewThatFits(in: .vertical) {
            strip(showsSize: true)
            strip(showsSize: false)
        }
        .frame(maxHeight: Self.reservedHeight - DesignTokens.Space.m, alignment: .bottom)
        .font(.callout)
        .padding(.horizontal, DesignTokens.Space.m)
        .padding(.bottom, DesignTokens.Space.m)
        .animation(reduceMotion ? nil : .default, value: noticeSerial)
        .task(id: noticeSerial) {
            guard model.noticeSerial == noticeSerial, let notice = model.notice else { return }
            // Status text is silent for VoiceOver unless it is posted, and a timeout must not
            // remove it before a person who needs more time has read it.
            presentation.announce(EditorStrings.message(notice))
            guard !EditorNoticePresentation.persists(notice) else { return }
            do {
                try await presentation.waitToDismiss(presentation.autoDismissDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, model.noticeSerial == noticeSerial else { return }
            model.dismissNotice()
        }
    }

    private func strip(showsSize: Bool) -> some View {
        HStack(alignment: .bottom, spacing: DesignTokens.Space.s) {
            if showsSize {
                HStack(spacing: DesignTokens.Space.s) {
                    CanvasSizeLabel(model: model)
                    Divider().frame(height: 12)
                    ZoomMenu(model: model)
                    if model.baseImage == nil {
                        Divider().frame(height: 12)
                        PreviewPendingLabel(model: model)
                    }
                }
                .padding(.horizontal, DesignTokens.Space.m)
                .padding(.vertical, 6)
                .floatingHUDStyle(cornerRadius: DesignTokens.Radius.pill, capsule: true)
                .compositingGroup()
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            }

            CollapsedCosmeticWarning(model: model, panes: panes)
                .compositingGroup()
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)

            Spacer(minLength: DesignTokens.Space.s)

            if model.notice != nil || model.isExporting {
                HStack(spacing: DesignTokens.Space.s) {
                    if let notice = model.notice {
                        EditorNoticeLabel(
                            text: EditorStrings.message(notice),
                            systemImage: EditorNoticePresentation.isProblem(notice)
                                ? "exclamationmark.triangle" : "info.circle",
                            styled: false
                        )
                        .transition(reduceMotion ? .identity : .opacity)
                        if EditorNoticePresentation.persists(notice) {
                            Button(String(localized: "Dismiss", table: "Editor")) { model.dismissNotice() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel(String(localized: "Dismiss notice", table: "Editor"))
                        }
                    }
                    if model.isExporting {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(String(localized: "Exporting", table: "Editor"))
                        Button(String(localized: "Cancel Export", table: "Editor")) { model.cancelExport() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if case .exported(let outcome) = model.notice, let url = outcome.uploadedURL {
                        Link("View on GitHub", destination: url).controlSize(.small)
                    }
                }
                .padding(.horizontal, DesignTokens.Space.m)
                .padding(.vertical, DesignTokens.Space.s)
                .floatingHUDStyle(cornerRadius: DesignTokens.Radius.container, capsule: false)
                .compositingGroup()
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            }
        }
    }
}

private struct CanvasSizeLabel: View {
    let model: EditorModel

    var body: some View {
        Text(EditorFormat.size(model.document.canvasSize))
            .monospacedDigit()
            .help(String(localized: "Canvas size in document pixels", table: "Editor"))
    }
}

private struct PreviewPendingLabel: View {
    let model: EditorModel

    var body: some View {
        if model.baseImage == nil {
            Text(String(localized: "Rendering preview…", table: "Editor"))
                .foregroundStyle(.secondary)
        }
    }
}

private struct CollapsedCosmeticWarning: View {
    let model: EditorModel
    let panes: EditorPanes

    var body: some View {
        if panes.inspectorCollapsed && model.showsCosmeticWarning {
            CosmeticWarning(identifier: "status.cosmeticWarning")
        }
    }
}

private struct ZoomMenu: View {
    let model: EditorModel

    var body: some View {
        Menu {
            Button(String(localized: "Zoom to Fit (⌘0)", table: "Editor")) { model.zoomToFit() }
            Button(String(localized: "Actual Pixels (⌘1)", table: "Editor")) { model.zoomToActualPixels() }
            Button(String(localized: "Zoom In (⌘+)", table: "Editor")) { model.zoomIn() }
            Button(String(localized: "Zoom Out (⌘−)", table: "Editor")) { model.zoomOut() }
            Button(String(localized: "Zoom to Selection", table: "Editor")) { model.zoomToSelection() }
                .disabled(model.selection.isEmpty)
            Divider()
            ForEach([25.0, 50, 100, 200, 400, 800], id: \.self) { percent in
                Button(EditorFormat.percent(percent)) {
                    model.setZoom(percent / 100 / max(model.backingScale, 0.5))
                }
            }
        } label: {
            Text(EditorFormat.percent(model.zoomPercent)).monospacedDigit()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(String(localized: "Zoom. Actual Pixels shows one image pixel per screen pixel.", table: "Editor"))
        .accessibilityLabel(String(localized: "Zoom", table: "Editor"))
        .accessibilityValue(EditorFormat.percent(model.zoomPercent))
    }
}
