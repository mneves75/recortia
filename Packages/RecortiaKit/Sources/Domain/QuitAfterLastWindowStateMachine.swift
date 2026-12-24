/// Whether Recortia quits after its last window closes (FR-01). An export or a file being opened
/// finishes first, so the decision can stay open and is made again when something changes.
/// `specs/tla/QuitAfterLastWindow.tla` describes every step.
public struct QuitAfterLastWindowStateMachine: Hashable, Sendable {
    public enum Decision: Hashable, Sendable {
        /// Keep running in the menu bar.
        case stay
        /// Decide again when something changes.
        case wait
        /// Request termination, which still asks about unexported edits.
        case quit
    }

    /// The close whose decision is open: none once it was made, or a capture replaced it.
    public private(set) var openClose: UInt64?
    private var closes: UInt64 = 0

    public init() {}

    public mutating func lastWindowClosed() -> UInt64 {
        closes &+= 1
        openClose = closes
        return closes
    }

    public mutating func captureStarted() { openClose = nil }

    public mutating func decide(
        close: UInt64, keepsRunning: Bool, isBusy: Bool, hasWindow: Bool, isCapturing: Bool
    ) -> Decision {
        guard close == openClose else { return .stay }
        if isBusy, !keepsRunning, !isCapturing { return .wait }
        openClose = nil
        return keepsRunning || isCapturing || hasWindow ? .stay : .quit
    }
}
