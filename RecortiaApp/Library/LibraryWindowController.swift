import AppKit
import Features
import SwiftUI

/// Ordinary AppKit window hosting `LibraryView` with Recortia's Space policy and Dock presence
/// rules (FR-01, ADR-007, ADR-015).
@MainActor
final class LibraryWindowController: NSWindowController, NSWindowDelegate {
    private let model: LibraryModel

    init(
        model: LibraryModel,
        onChooseFolder: @escaping @MainActor () -> Void,
        onOpenInEditor: @escaping @MainActor (URL) -> Void,
        onRevealInFinder: @escaping @MainActor (URL) -> Void
    ) {
        self.model = model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.title = String(localized: "Library")
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        SpacePolicy.follow(window)
        let host = NSHostingController(
            rootView: LibraryView(
                model: model, onChooseFolder: onChooseFolder,
                onOpenInEditor: onOpenInEditor, onRevealInFinder: onRevealInFinder))
        host.sceneBridgingOptions = [.toolbars]
        window.contentViewController = host
        super.init(window: window)
        window.delegate = self
    }

    func windowWillClose(_ notification: Notification) {
        model.clearThumbnails()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func present(rootURL: URL?) {
        model.reload(root: rootURL)
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.isVisible { window.center(on: ScreenChoice.screen()) }
        AppPresence.shared.present(window)
    }
}
