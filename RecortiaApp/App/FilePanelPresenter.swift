import AppKit
import Domain
import UniformTypeIdentifiers

/// Presents `NSOpenPanel` and `NSSavePanel` dialogs with Recortia's Space policy and Dock presence
/// rules (FR-01, ADR-007).
///
/// Every file panel applies `SpacePolicy.follow(panel)` before activating the app, so activation
/// cannot switch Spaces, and refreshes `AppPresence` on dismissal because AppKit orders finished
/// file panels out rather than closing them. `present(_:)` runs modelessly through
/// `panel.begin(completionHandler:)`; only `runModal(_:)` runs app-modal.
@MainActor
enum FilePanelPresenter {
    /// Runs `panel` asynchronously without blocking the main run loop; cancelling the calling task
    /// dismisses the panel and returns nil.
    static func present(_ panel: NSSavePanel) async -> URL? {
        guard !Task.isCancelled else { return nil }
        SpacePolicy.follow(panel)
        AppPresence.shared.activate()
        defer {
            panel.orderOut(nil)
            AppPresence.shared.setNeedsRefresh()
        }
        let response = await CancellableModalPrompt().run(
            begin: { panel.begin(completionHandler: $0) }, dismiss: { panel.cancel(nil) })
        return response == .OK ? panel.url : nil
    }

    /// Runs `panel` synchronously for callers whose API requires a synchronous choice (such as
    /// `SettingsStore`'s automatic-save folder picker).
    static func runModal(_ panel: NSSavePanel) -> URL? {
        SpacePolicy.follow(panel)
        AppPresence.shared.activate()
        defer {
            panel.orderOut(nil)
            AppPresence.shared.setNeedsRefresh()
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func exportSavePanel(options: ExportOptions) -> NSSavePanel {
        let panel = NSSavePanel()
        // Automatic offers the PNG name; the save then takes the extension of the format chosen.
        panel.allowedContentTypes =
            switch options.formatChoice {
            case .fixed(.png): [.png]
            case .fixed(.jpeg): [.jpeg]
            case .fixed(.heic): [.heic]
            case .automatic: [.png, .jpeg]
            }
        panel.nameFieldStringValue = options.filenameTemplate.name(for: Date(), format: options.format).name(attempt: 1)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        return panel
    }

    static func openImage() async -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        return await present(panel)
    }

    static func chooseFolder(prompt: String = "Choose") async -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return await present(panel)
    }

    static func savePDFPanel(suggestedName: String = "Recortia-Library.pdf") async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        return await present(panel)
    }

    static func saveStitchPanel(suggestedName: String = "Recortia-Stitch.png") async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        return await present(panel)
    }
}

/// Bridges an AppKit completion-handler modal prompt to structured concurrency so cancelling the
/// enclosing task dismisses the prompt and resumes with `.abort`. So does an answer nobody has acted on
/// when the screen locks or the Mac goes to sleep: the export it allows would start unseen. A prompt that
/// stays open through the lock takes its answer afterwards.
@MainActor
final class CancellableModalPrompt {
    private var completion: CheckedContinuation<NSApplication.ModalResponse, Never>?
    private static var interruptions = 0
    private var interruptionsAtAnswer = 0

    static func dropUnreadAnswers() { interruptions += 1 }

    func run(
        begin: (@escaping @MainActor (NSApplication.ModalResponse) -> Void) -> Void,
        dismiss: @escaping @MainActor () -> Void
    ) async -> NSApplication.ModalResponse {
        let response: NSApplication.ModalResponse = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .abort)
                    return
                }
                completion = continuation
                begin { [weak self] in self?.finish($0) }
            }
        } onCancel: {
            Task { @MainActor in
                guard self.completion != nil else { return }
                dismiss()
                self.finish(.abort)
            }
        }
        return interruptionsAtAnswer == Self.interruptions ? response : .abort
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        let continuation = completion
        completion = nil
        interruptionsAtAnswer = Self.interruptions
        continuation?.resume(returning: response)
    }
}
