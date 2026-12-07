import AppKit
import Features
import KeyboardShortcuts

/// AppKit status-bar controller (`NSStatusBar.system.statusItem`) replacing SwiftUI `MenuBarExtra`.
///
/// Owning the `NSStatusItem` in AppKit decouples the menu-bar icon from SwiftUI scene lifetimes
/// (so closing all windows or hiding/showing the icon never tears down the app's scene graph),
/// supports native ⌘-drag removal synced back to `showsMenuBarIcon`, and pops the menu using a
/// screen-space anchor on the next run-loop turn so it stays reliable over another app's
/// fullscreen Space on macOS 26 and 27.
@MainActor
final class StatusBarController: NSObject {
    private let model: AppModel
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var visibilityLoop: ObservationLoop?
    private var visibilityObservation: NSKeyValueObservation?
    private var isPopUpPending = false
    private var isInvalidated = false

    private var commandItems: [(command: AppCommand, shortcut: KeyboardShortcuts.Name?, item: NSMenuItem)] = []
    private var openLibraryItem: NSMenuItem?
    private var checkForUpdatesItem: NSMenuItem?

    init(model: AppModel) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        configureStatusItem()
        buildMenu()
        syncVisibilityFromPreferences()
        visibilityLoop = ObservationLoop { [weak self] in
            self?.syncVisibilityFromPreferences()
        }
        visibilityObservation = statusItem.observe(\.isVisible, options: [.new]) { [weak self] _, change in
            guard let visible = change.newValue else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isInvalidated else { return }
                guard visible != self.model.settings.preferences.showsMenuBarIcon else { return }
                self.model.setShowsMenuBarIcon(visible)
            }
        }
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        visibilityLoop = nil
        visibilityObservation?.invalidate()
        visibilityObservation = nil
        for entry in commandItems where entry.shortcut != nil {
            entry.item.setShortcut(for: nil)
        }
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private func configureStatusItem() {
        statusItem.behavior = .removalAllowed
        statusItem.autosaveName = "dev.mvneves.Recortia.statusItem"
        guard let button = statusItem.button else { return }
        let image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: String(localized: "Recortia"))
        image?.isTemplate = true
        button.image = image
        button.target = self
        button.action = #selector(showMenu(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func syncVisibilityFromPreferences() {
        guard !isInvalidated else { return }
        let shouldShow = model.settings.preferences.showsMenuBarIcon
        guard statusItem.isVisible != shouldShow else { return }
        statusItem.isVisible = shouldShow
    }

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.removeAllItems()
        commandItems.removeAll()

        addCommand(.captureRegion, shortcut: .captureRegion)
        addCommand(.captureDisplay, shortcut: .captureDisplay)
        addCommand(.captureWindow, shortcut: .captureWindow)
        addCommand(.captureWithDelay, shortcut: .captureWithDelay)
        addCommand(.repeatLastRegion, shortcut: .repeatLastRegion)
        menu.addItem(.separator())
        addCommand(.scrollingCapture, shortcut: .scrollingCapture)
        addCommand(.captureText, shortcut: .captureText)
        menu.addItem(.separator())
        addCommand(.openImage)
        addCommand(.pasteImage)
        let library = NSMenuItem(
            title: String(localized: "Open Library…"), action: #selector(openLibrary), keyEquivalent: "0")
        library.keyEquivalentModifierMask = .command
        library.target = self
        menu.addItem(library)
        openLibraryItem = library
        addCommand(.reopenClosedCapture, keyEquivalent: "t", modifiers: [.command, .shift])
        addCommand(.closeAllWindows, keyEquivalent: "w", modifiers: [.option, .command])
        menu.addItem(.separator())

        let pinsParent = NSMenuItem(title: String(localized: "Pins"), action: nil, keyEquivalent: "")
        let pinsSubmenu = NSMenu(title: String(localized: "Pins"))
        pinsSubmenu.autoenablesItems = false
        addCommand(.bringPinsForward, to: pinsSubmenu)
        addCommand(.closeAllPins, to: pinsSubmenu)
        addCommand(.unlockAllPins, to: pinsSubmenu)
        pinsParent.submenu = pinsSubmenu
        menu.addItem(pinsParent)
        menu.addItem(.separator())

        addCommand(.settings, keyEquivalent: ",", modifiers: .command)
        addCommand(.about)
        checkForUpdatesItem = addCommand(.checkForUpdates)
        addCommand(.featureTour)
        menu.addItem(.separator())
        addCommand(.quit, keyEquivalent: "q", modifiers: .command)
    }

    @discardableResult
    private func addCommand(
        _ command: AppCommand,
        shortcut: KeyboardShortcuts.Name? = nil,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        to targetMenu: NSMenu? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: command.title, action: #selector(performCommand(_:)), keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.representedObject = command.rawValue
        (targetMenu ?? menu).addItem(item)
        commandItems.append((command, shortcut, item))
        return item
    }

    /// Refreshes live enabled states, visibility, and active global shortcut hints right before pop-up.
    func updateMenu() {
        for entry in commandItems {
            entry.item.isEnabled = model.isEnabled(entry.command)
            if let shortcut = entry.shortcut {
                let isActive = model.shortcutStatus.state(of: shortcut.rawValue) == .active
                entry.item.setShortcut(for: isActive ? shortcut : nil)
            }
        }
        checkForUpdatesItem?.isHidden = !model.features.updater.isOffered
    }

    /// Runs on mouse-up and pops the menu up on the next run-loop turn using a screen-space anchor,
    /// avoiding nested tracking loops and opening reliably above fullscreen Spaces.
    @objc private func showMenu(_ button: NSStatusBarButton) {
        guard !isPopUpPending, !isInvalidated, let window = button.window else { return }
        let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        let leading = NSApp.userInterfaceLayoutDirection == .rightToLeft ? button.bounds.maxX : button.bounds.minX
        let anchor = window.convertPoint(toScreen: button.convert(NSPoint(x: leading, y: bottom), to: nil))

        isPopUpPending = true
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self, weak button] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPopUpPending = false
                guard !self.isInvalidated, let button else { return }
                self.updateMenu()
                button.highlight(true)
                defer { button.highlight(false) }
                self.menu.popUp(positioning: nil, at: anchor, in: nil)
            }
        }
    }

    @objc private func performCommand(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let command = AppCommand(rawValue: raw) else { return }
        model.perform(command)
    }

    @objc private func openLibrary() {
        model.showLibrary()
    }

    /// Builds the Dock right-click menu listing open switchable windows (non-`NSDocument` apps do
    /// not get one automatically) plus quick actions and Close All Windows.
    static func makeDockMenu(for model: AppModel) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let windows = AppPresence.shared.switchableWindows.sorted { lhs, rhs in
            let left = lhs.title.isEmpty ? String(localized: "Recortia") : lhs.title
            let right = rhs.title.isEmpty ? String(localized: "Recortia") : rhs.title
            return left.localizedStandardCompare(right) == .orderedAscending
        }
        if !windows.isEmpty {
            for window in windows {
                let title = window.title.isEmpty ? String(localized: "Recortia") : window.title
                let item = ClosureMenuItem.make(title) { [weak window] in
                    guard let window else { return }
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    AppPresence.shared.present(window)
                }
                if window.isMiniaturized {
                    item.state = .mixed
                } else if window.isKeyWindow {
                    item.state = .on
                }
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let closeAll = ClosureMenuItem.make(AppCommand.closeAllWindows.title) { [weak model] in
                model?.perform(.closeAllWindows)
            }
            closeAll.isEnabled = model.isEnabled(.closeAllWindows)
            menu.addItem(closeAll)
            menu.addItem(.separator())
        }
        let capture = ClosureMenuItem.make(AppCommand.captureRegion.title) { [weak model] in
            model?.perform(.captureRegion)
        }
        capture.isEnabled = model.isEnabled(.captureRegion)
        menu.addItem(capture)
        menu.addItem(
            ClosureMenuItem.make(String(localized: "Open Library…")) { [weak model] in
                model?.showLibrary()
            })
        menu.addItem(
            ClosureMenuItem.make(AppCommand.settings.title) { [weak model] in
                model?.perform(.settings)
            })
        return menu
    }
}
