import Foundation

/// Every command the menu-bar menu and global shortcuts can trigger (FR-01).
enum AppCommand: String, CaseIterable, Identifiable, Sendable {
    case captureRegion
    case captureDisplay
    case captureWindow
    case captureWithDelay
    case repeatLastRegion
    case scrollingCapture
    case captureText
    /// Every capture mode in a menu at the pointer (the default ⇧⌘5, like the macOS Screenshot
    /// options). Reached by its shortcut; the menu-bar menu already lists the modes.
    case captureMenu
    case openImage
    case pasteImage
    /// The last closed editor's document, kept in memory for a while (B-6, `ClosedCaptureSlot`).
    case reopenClosedCapture
    /// Closes every open window (editors, Settings, Library, onboarding, pins) while keeping
    /// Recortia running in the menu bar when `keepsRunningInMenuBar` is on.
    case closeAllWindows
    case bringPinsForward
    case closeAllPins
    /// Turns click-through off on every pin; a click-through pin cannot be clicked (ADR-007).
    case unlockAllPins
    case settings
    case featureTour
    case reportProblem
    case about
    /// Shown only in a build that can verify updates (FP-024).
    case checkForUpdates
    case quit

    var id: String { rawValue }

    /// The capture modes, in menu order: the menu-bar menu and the capture menu list these.
    static let captureModes: [AppCommand] = [
        .captureRegion, .captureDisplay, .captureWindow, .captureWithDelay, .repeatLastRegion, .scrollingCapture,
        .captureText,
    ]

    var title: String {
        switch self {
        case .captureRegion: String(localized: "Capture Region")
        case .captureDisplay: String(localized: "Capture Display")
        case .captureWindow: String(localized: "Capture Window")
        case .captureWithDelay: String(localized: "Capture with Delay…")
        case .repeatLastRegion: String(localized: "Repeat Last Region")
        case .scrollingCapture: String(localized: "Scrolling Capture")
        case .captureText: String(localized: "Capture Text (OCR)")
        case .captureMenu: String(localized: "Show Capture Menu")
        case .openImage: String(localized: "Open Image…")
        case .pasteImage: String(localized: "Paste Image")
        case .reopenClosedCapture: String(localized: "Reopen Closed Capture")
        case .closeAllWindows: String(localized: "Close All Windows")
        case .bringPinsForward: String(localized: "Bring Pins Forward")
        case .closeAllPins: String(localized: "Close All Pins")
        case .unlockAllPins: String(localized: "Unlock All Pins")
        case .settings: String(localized: "Settings…")
        case .featureTour: String(localized: "Feature Tour")
        case .reportProblem: String(localized: "Report a Problem…")
        case .about: String(localized: "About Recortia")
        case .checkForUpdates: String(localized: "Check for Updates…")
        case .quit: String(localized: "Quit Recortia")
        }
    }
}

/// What the menu and shortcuts call. The composition root implements it; a command whose backend
/// is not wired reports `isEnabled == false` instead of pretending to work (SPEC §11).
@MainActor
protocol AppActions: AnyObject {
    func isEnabled(_ command: AppCommand) -> Bool
    func perform(_ command: AppCommand)
}
