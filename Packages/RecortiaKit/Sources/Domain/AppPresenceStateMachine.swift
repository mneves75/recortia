/// Whether Recortia is in the Dock and the app switcher: while it has a window to return to (FR-01).
/// `specs/tla/AppPresenceLifecycle.tla` describes every step.
public struct AppPresenceStateMachine: Hashable, Sendable {
    public enum Refresh: Hashable, Sendable {
        /// There is a window to return to.
        case present
        /// A capture ordered the windows out for a moment, or the person hid the app: nothing changes.
        case unchanged
        /// No window is left; `lastClosed` when the person has just closed it.
        case gone(lastClosed: Bool)
    }

    private var holds = 0
    private var hasClosed = false

    public init() {}

    public var isHeld: Bool { holds > 0 }

    public mutating func beginHold() { holds += 1 }

    public mutating func endHold() { holds = max(0, holds - 1) }

    public mutating func windowClosed() { hasClosed = true }

    /// A close counts for the first refresh after it only: later the person has moved on.
    public mutating func refresh(hasWindow: Bool, isHidden: Bool) -> Refresh {
        defer { hasClosed = false }
        if hasWindow { return .present }
        return isHeld || isHidden ? .unchanged : .gone(lastClosed: hasClosed)
    }
}
