import AppKit
import Features

/// Temporarily removes the app's existing windows before a capture command runs. Selection
/// panels created afterwards stay usable; documents and previously hidden windows are untouched.
@MainActor
final class CaptureWindowVisibility: NSObject {
    private struct SuspendedWindow {
        weak var window: NSWindow?
    }

    private let capture: CaptureCoordinator
    private let scroll: ScrollSessionModel
    private let isStartingScroll: @MainActor @Sendable () -> Bool
    private var suspended: [SuspendedWindow]?
    private var loop: ObservationLoop?
    var onSuspensionChange: ((Bool) -> Void)?

    init(
        capture: CaptureCoordinator, scroll: ScrollSessionModel,
        isStartingScroll: @escaping @MainActor @Sendable () -> Bool
    ) {
        self.capture = capture
        self.scroll = scroll
        self.isStartingScroll = isStartingScroll
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        loop = ObservationLoop { [weak self] in self?.restoreIfFinished() }
    }

    func suspend(including panels: [NSWindow]) {
        // A replacement selection must retain the original snapshot, not the capture UI.
        guard suspended == nil else { return }
        // Hiding a parent also hides its children/sheet. Ordering a child out separately would
        // detach it from its parent, breaking sheet and auxiliary-panel ownership on restore.
        // Windows on other Spaces cannot appear in this capture; ordering them back in would move
        // windows that follow the active Space onto this one (FR-01).
        // Both Quick Actions panels float. Preserve their current stacking for the back-order restore.
        let panelOrder = panels.count < 2 ? [] : (NSWindow.windowNumbers(options: [])?.map(\.intValue) ?? [])
        let orderedPanels = panels.sorted {
            let first = panelOrder.firstIndex(of: $0.windowNumber) ?? panelOrder.count
            let second = panelOrder.firstIndex(of: $1.windowNumber) ?? panelOrder.count
            return first < second
        }
        var appWindows: [NSWindow] = []
        // Include NSPanel instances (pins, drag chips) excluded from `NSApp.orderedWindows`, while
        // keeping status-bar system chrome and the region overlays themselves untouched.
        NSApp.enumerateWindows(options: [.orderedFrontToBack]) { window, _ in
            guard !panels.contains(where: { $0 === window }),
                !(window is OverlayWindow),
                window.level != .statusBar,
                window is PinPanel || window is DragChipPanel || window is any SwitchableAtAnyLevel
                    || window.styleMask.contains(.titled) || window.level == .normal || window.level == .modalPanel
            else { return }
            appWindows.append(window)
        }
        let windows = (orderedPanels + appWindows).filter {
            $0.isVisible && $0.isOnActiveSpace && !$0.isMiniaturized && $0.parent == nil && $0.sheetParent == nil
        }
        suspended = windows.map { SuspendedWindow(window: $0) }
        onSuspensionChange?(true)
        // The hidden windows still exist for the user: Recortia stays in ⌘Tab and the Dock.
        AppPresence.shared.beginHold()
        for window in windows { window.orderOut(nil) }
    }

    func restoreIfFinished() {
        // Read both observable states even before there is a snapshot, so the loop stays armed.
        let stillCapturing = capture.state.isActive
        let startingScroll = isStartingScroll()
        let scrolling: Bool
        switch scroll.state {
        case .selecting, .armed, .collecting, .paused: scrolling = true
        default: scrolling = false
        }
        guard !stillCapturing, !scrolling, !startingScroll, let windows = suspended else { return }
        suspended = nil
        defer { AppPresence.shared.endHold() }
        // Back ordering preserves the prior relative order and never replaces the new editor's
        // key/main window, activates the app, or takes focus from the user's target application.
        for entry in windows {
            guard let window = entry.window, !window.isVisible, !window.isMiniaturized else { continue }
            window.orderBack(nil)
        }
        onSuspensionChange?(false)
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        suspended?.removeAll { $0.window == nil || $0.window === window }
    }
}
