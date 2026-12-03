import AppKit
import Domain
import Features
import SwiftUI

/// Ordinary AppKit window hosting `LibraryView` with Recortia's Space policy and Dock presence
/// rules (FR-01, ADR-007, ADR-015).
@MainActor
final class LibraryWindowController: NSWindowController {
    private let model: LibraryModel

    init(
        model: LibraryModel,
        onChooseFolder: @escaping @MainActor () -> Void,
        onOpenInEditor: @escaping @MainActor (URL) -> Void,
        onRevealInFinder: @escaping @MainActor (URL) -> Void,
        onCopy: @escaping @MainActor (Domain.LibraryItem) -> Void
    ) {
        self.model = model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = String(localized: "Recortia Library")
        window.isReleasedWhenClosed = false
        window.center()
        SpacePolicy.follow(window)
        window.contentViewController = NSHostingController(
            rootView: LibraryView(
                model: model, onChooseFolder: onChooseFolder,
                onOpenInEditor: onOpenInEditor, onRevealInFinder: onRevealInFinder, onCopy: onCopy))
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func present(rootURL: URL?) {
        model.reload(root: rootURL)
        guard let window else { return }
        AppPresence.shared.present(window)
    }
}
