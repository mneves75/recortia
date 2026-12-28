/// The feature work that a lock and sleep both end: nothing starts, reads or exports while nobody
/// can see it (PERM-02). The app calls `stop` and ends what only the app knows, such as a panel.
///
/// `InterruptionTests` interrupts every kind of work at every service call it waits for, through
/// this same list, and fails for work that nobody decided about.
@MainActor
public struct UnattendedWork {
    public enum Cause: CaseIterable, Sendable {
        case screenLocked
        case sleeping
    }

    private let capture: CaptureCoordinator
    private let scroll: ScrollSessionModel
    private let quickActions: QuickActionsModel
    private let export: ExportCoordinator
    private let pins: PinsModel
    private let library: LibraryModel

    public init(
        capture: CaptureCoordinator, scroll: ScrollSessionModel, quickActions: QuickActionsModel,
        export: ExportCoordinator, pins: PinsModel, library: LibraryModel
    ) {
        self.capture = capture
        self.scroll = scroll
        self.quickActions = quickActions
        self.export = export
        self.pins = pins
        self.library = library
    }

    public func stop(because cause: Cause, editors: [EditorModel]) {
        switch cause {
        case .screenLocked:
            capture.interrupt(because: .screenLocked)
            scroll.interrupt(because: .screenLocked)
        case .sleeping:
            capture.cancel()
            scroll.cancelForSleep()
        }
        quickActions.dismiss()
        for editor in editors { editor.cancelRecognition() }
        export.revokeLibraryCopies()
        export.cancel()
        pins.cancelRendering()
        library.cancelExports()
    }
}
