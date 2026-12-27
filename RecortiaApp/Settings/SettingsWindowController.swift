import AppKit
import SwiftUI

/// Recortia's Settings window (FR-14), owned in AppKit with native toolbar tabs.
///
/// SwiftUI's `Settings` scene creates and orders its window inside `openSettings`, before any
/// Space policy can exist; on macOS 27 a fresh one switched the user out of another app's
/// fullscreen Space. This window follows the active Space from the moment it exists (FR-01).
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
        super.init()
    }

    func show() {
        if window == nil {
            let created = Self.makeWindow(model: model)
            created.delegate = self
            window = created
        }
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.isVisible { window.center(on: ScreenChoice.screen()) }
        AppPresence.shared.present(window)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === window else { return }
        closed.toolbar = nil
        closed.contentViewController = nil
        closed.delegate = nil
        window = nil
    }

    static func makeWindow(model: AppModel) -> NSWindow {
        let window = NSWindow(contentViewController: makeTabs(model: model))
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        SpacePolicy.follow(window)
        return window
    }

    /// One toolbar tab per area, as macOS Settings windows show them; the window title follows
    /// the selected tab, and each pane is as tall as its content.
    static func makeTabs(model: AppModel) -> NSTabViewController {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        let specs: [(String, String)] = [
            (String(localized: "General"), "gearshape"),
            (String(localized: "Shortcuts"), "keyboard"),
            (String(localized: "Capture"), "camera.viewfinder"),
            (String(localized: "Export"), "square.and.arrow.up"),
            (String(localized: "GitHub"), "icloud.and.arrow.up"),
            (String(localized: "Privacy"), "hand.raised"),
            (String(localized: "Text Recognition"), "text.viewfinder"),
        ]
        for (index, (title, symbol)) in specs.enumerated() {
            guard let content = tabContent(at: index, model: model) else { continue }
            let pane = NSHostingController(rootView: content.frame(width: 560))
            pane.sizingOptions = [.preferredContentSize]
            pane.title = title
            let item = NSTabViewItem(viewController: pane)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            tabs.addTabViewItem(item)
        }
        return tabs
    }

    static func tabContent(at index: Int, model: AppModel) -> AnyView? {
        switch index {
        case 0:
            AnyView(
                GeneralSettingsTab(
                    settings: model.settings, loginItem: model.features.loginItem,
                    setShowsMenuBarIcon: model.setShowsMenuBarIcon, updater: model.features.updater))
        case 1:
            AnyView(
                ShortcutsSettingsTab(status: model.shortcutStatus, onRestoreDefaults: model.restoreDefaultShortcuts))
        case 2:
            AnyView(CaptureSettingsTab(settings: model.settings, accessibility: model.features.services.accessibility))
        case 3:
            AnyView(
                ExportSettingsTab(
                    settings: model.settings, folders: model.features.services.folders,
                    chooseFolder: model.chooseSaveFolder, report: model.report,
                    chooseLibraryFolder: model.chooseLibraryFolderPanel))
        case 4:
            AnyView(
                GitHubUploadSettings(
                    settings: model.settings, credentials: model.features.services.githubCredentials))
        case 5:
            AnyView(PrivacySettingsTab(settings: model.settings, diagnostics: model.features.diagnostics))
        case 6:
            AnyView(OCRSettingsTab(settings: model.settings, languages: model.features.ocrLanguages))
        default: nil
        }
    }
}
