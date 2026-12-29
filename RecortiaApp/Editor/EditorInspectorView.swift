import CoreGraphics
import Domain
import Features
import Imaging
import SwiftUI

/// The inspector: what the person is working on, and nothing else. Format holds the selection,
/// the active tool's style and the redaction wording; Image holds size, background, images and
/// text/QR recognition. The shown tab follows selection and tool until the person picks one.
struct EditorInspectorView: View {
    let model: EditorModel
    let actions: any EditorWindowActions
    /// Holds the person's tab choice, which View › Inspector also sets.
    let panes: EditorPanes
    @State private var coalescer = ChangeCoalescer()
    /// The recognized-text format chosen in this editor; nil follows the preference. Kept here so
    /// switching tabs does not discard it.
    @State private var ocrTextMode: OCRTextMode?

    var body: some View {
        let hasFormat = EditorInspectorTab.hasFormat(model)
        let tab = EditorInspectorTab.shown(chosen: panes.chosenInspectorTab, model: model)
        VStack(spacing: 0) {
            Picker(selection: Binding(get: { tab }, set: { panes.chosenInspectorTab = $0 })) {
                Text("Format", tableName: "Editor").tag(EditorInspectorTab.format)
                Text("Image", tableName: "Editor").tag(EditorInspectorTab.image)
            } label: {
                Text("Inspector", tableName: "Editor")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("inspector.tab")
            .padding(.horizontal, DesignTokens.Space.m)
            .padding(.top, DesignTokens.Space.s)
            // The cosmetic warning stays visible whichever tab is shown (FR-06).
            if model.showsCosmeticWarning {
                CosmeticWarning()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DesignTokens.Space.m)
                    .padding(.top, DesignTokens.Space.m)
            }
            Form {
                switch tab {
                case .format:
                    if hasFormat {
                        FormatTab(model: model, coalescer: coalescer)
                    } else {
                        Text("Select an object or choose a tool.", tableName: "Editor")
                            .foregroundStyle(.secondary)
                    }
                case .image:
                    BackgroundSection(model: model, coalescer: coalescer)
                    FramingDecorationSection(model: model, coalescer: coalescer)
                    SizeSection(model: model)
                    TransformSection(model: model)
                    ImagesSection(model: model, actions: actions)
                    RecognitionSection(model: model, mode: $ocrTextMode)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            // No edit can start while automatic masking runs (FR-06 amendment).
            .disabled(model.isMaskingPending)
        }
        .controlSize(.small)
        // An opaque column over the window background (decisions 2026-11-20).
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: model.selection) { panes.chosenInspectorTab = nil }
        .onChange(of: model.tool) { panes.chosenInspectorTab = nil }
    }
}

/// Inspector state kept for this app session: the Position and Size disclosure starts collapsed
/// and stays as the person left it, in every editor, until the app quits.
@Observable
final class InspectorSessionState {
    static let shared = InspectorSessionState()
    var showsPositionAndSize = false
}
