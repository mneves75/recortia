import AppKit
import Features
import KeyboardShortcuts
import os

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
    /// Synchronously suppresses KVO echo during preference-driven writes and orders any off-main
    /// KVO delivery against both a monotonic local generation and `SettingsStore.menuBarIconRevision`
    /// so stale callbacks can never overwrite a newer synchronous preference choice.
    private let visibilitySyncState = OSAllocatedUnfairLock(
        initialState: (syncing: false, generation: UInt64(0), prefRevision: UInt64(0)))
    private var isPopUpPending = false
    private var isInvalidated = false

    private var commandItems: [(command: AppCommand, shortcut: KeyboardShortcuts.Name?, item: NSMenuItem)] = []
    private var openLibraryItem: NSMenuItem?
    private var checkForUpdatesItem: NSMenuItem?

    /// Current AppKit visibility of the underlying `NSStatusItem`.
    var isItemVisible: Bool { statusItem.isVisible }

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
        let syncState = visibilitySyncState
        visibilityObservation = statusItem.observe(\.isVisible, options: [.new]) { [weak self] _, change in
            guard let visible = change.newValue else { return }
            let token: (generation: UInt64, prefRevision: UInt64)? = syncState.withLock { state in
                guard !state.syncing else { return nil }
                state.generation &+= 1
                return (state.generation, state.prefRevision)
            }
            guard let token else { return }
            let apply: @MainActor () -> Void = { [weak self] in
                guard let self, !self.isInvalidated,
                    syncState.withLock({ $0.generation == token.generation }),
                    self.model.settings.menuBarIconRevision == token.prefRevision,
                    self.statusItem.isVisible == visible,
                    visible != self.model.settings.preferences.showsMenuBarIcon
                else { return }
                self.model.setShowsMenuBarIcon(visible)
                let updatedRevision = self.model.settings.menuBarIconRevision
                syncState.withLock { $0.prefRevision = updatedRevision }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(apply)
            } else {
                Task { @MainActor in apply() }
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

    private var hasSyncedVisibility = false

    private func syncVisibilityFromPreferences() {
        guard !isInvalidated else { return }
        let iconState = model.settings.menuBarIconState
        let alreadySynced = visibilitySyncState.withLock { $0.prefRevision == iconState.revision }
        guard !hasSyncedVisibility || !alreadySynced else { return }
        hasSyncedVisibility = true
        visibilitySyncState.withLock { state in
            state.generation &+= 1
            state.prefRevision = iconState.revision
            state.syncing = true
        }
        defer { visibilitySyncState.withLock { $0.syncing = false } }
        if statusItem.isVisible != iconState.isVisible {
            statusItem.isVisible = iconState.isVisible
        }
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
            title: String(localized: "Open Library…"), action: #selector(openLibrary), keyEquivalent: "l")
        library.keyEquivalentModifierMask = [.command, .shift]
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
        addCommand(.reportProblem)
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

    /// Builds the Dock right-click menu listing open switchable windows using sanitized, localized
    /// labels (never exposing imported file basenames) plus quick actions and Close All Windows.
    static func makeDockMenu(for model: AppModel) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let labeledWindows = sanitizedDockEntries(for: AppPresence.shared.switchableWindows)
        if !labeledWindows.isEmpty {
            for (title, window) in labeledWindows {
                let item = ClosureMenuItem.make(title) { [weak window] in
                    guard let window else { return }
                    Self.activateFromDock(window)
                }
                if window.isMiniaturized {
                    item.state = .mixed
                } else if window.isKeyWindow {
                    item.state = .on
                }
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        if model.isEnabled(.closeAllWindows) {
            let closeAll = ClosureMenuItem.make(AppCommand.closeAllWindows.title) { [weak model] in
                model?.perform(.closeAllWindows)
            }
            closeAll.isEnabled = true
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

    /// Activates a switchable window chosen from the Dock menu without stripping `.canJoinAllSpaces`
    /// from pins or other all-Spaces windows.
    static func activateFromDock(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        if window is PinPanel || window.collectionBehavior.contains(.canJoinAllSpaces) {
            AppPresence.shared.activate()
            window.makeKeyAndOrderFront(nil)
            AppPresence.shared.windowDidAppear()
        } else {
            AppPresence.shared.present(window)
        }
    }

    private enum DockWindowKind: Int {
        case editor
        case pin
        case library
        case settings
        case onboarding
        case other

        var baseTitle: String {
            switch self {
            case .editor: String(localized: "Editor")
            case .pin: String(localized: "Pin")
            case .library: String(localized: "Library")
            case .settings: String(localized: "Settings")
            case .onboarding: String(localized: "Welcome to Recortia")
            case .other: String(localized: "Recortia")
            }
        }
    }

    private static func dockKind(of window: NSWindow) -> DockWindowKind {
        if window is EditorWindow || window.windowController is EditorWindowController { return .editor }
        if window is PinPanel { return .pin }
        if window.windowController is LibraryWindowController { return .library }
        if window.contentViewController is NSTabViewController { return .settings }
        if window.identifier?.rawValue == "recortia.onboarding" { return .onboarding }
        return .other
    }

    private static func sanitizedDockEntries(for windows: [NSWindow]) -> [(String, NSWindow)] {
        let grouped = windows.map { (kind: dockKind(of: $0), window: $0) }
            .sorted { lhs, rhs in
                if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
                return lhs.window.windowNumber < rhs.window.windowNumber
            }
        var totals: [DockWindowKind: Int] = [:]
        for entry in grouped { totals[entry.kind, default: 0] += 1 }
        var seen: [DockWindowKind: Int] = [:]
        return grouped.map { entry in
            let index = seen[entry.kind, default: 0] + 1
            seen[entry.kind] = index
            let title =
                (totals[entry.kind] ?? 0) > 1
                ? "\(entry.kind.baseTitle) \(index)"
                : entry.kind.baseTitle
            return (title, entry.window)
        }
    }
}
