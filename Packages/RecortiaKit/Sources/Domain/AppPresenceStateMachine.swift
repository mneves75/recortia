import Foundation

/// Pure coordinator state machine governing Recortia's Dock/⌘Tab visibility, focus return, and
/// last-switchable-window cleanup (`AppPresence`).
///
/// Proved safety invariants (`specs/tla/AppPresenceLifecycle.tla`):
/// - Any open switchable window, active temporary hold, or `alwaysShowsInDock` keeps `.regular`
///   activation policy.
/// - Cooperative focus return and last-window notifications fire only when `holds == 0`,
///   `!hasSwitchableWindows`, and `!isAppHidden`.
public struct AppPresenceStateMachine: Sendable, Equatable {
    public enum ActivationPolicy: String, Sendable, Equatable {
        case regular
        case accessory
    }

    public struct RefreshEffects: Sendable, Equatable {
        public let targetPolicy: ActivationPolicy
        public let shouldReturnFocus: Bool
        public let shouldNotifyLastWindowClosed: Bool
    }

    public private(set) var holds: Int = 0
    public private(set) var alwaysShowsInDock: Bool = false
    public private(set) var hasSwitchableWindows: Bool = false
    public private(set) var isAppHidden: Bool = false
    public private(set) var closedSwitchableWindow: Bool = false
    public private(set) var policy: ActivationPolicy = .accessory
    public private(set) var hasPreviousApp: Bool = false

    public init() {}

    @discardableResult
    public mutating func beginHold() -> ActivationPolicy {
        holds += 1
        policy = targetPolicy
        return policy
    }

    @discardableResult
    public mutating func endHold() -> RefreshEffects {
        if holds > 0 { holds -= 1 }
        return refresh()
    }

    /// Decrements holds without consuming `closedSwitchableWindow`, for callers that invoke
    /// `refresh(hasSwitchableWindows:appHidden:alwaysShowsInDock:previousAppPresent:)` afterward.
    public mutating func releaseHold() {
        if holds > 0 { holds -= 1 }
        policy = targetPolicy
    }

    @discardableResult
    public mutating func setAlwaysShowsInDock(_ value: Bool) -> RefreshEffects {
        alwaysShowsInDock = value
        return refresh()
    }

    @discardableResult
    public mutating func setAppHidden(_ value: Bool) -> RefreshEffects {
        isAppHidden = value
        return refresh()
    }

    @discardableResult
    public mutating func setHasSwitchableWindows(_ value: Bool) -> RefreshEffects {
        hasSwitchableWindows = value
        return refresh()
    }

    @discardableResult
    public mutating func recordPreviousApp(present: Bool) -> Bool {
        hasPreviousApp = present
        return hasPreviousApp
    }

    @discardableResult
    public mutating func clearPreviousApp() -> Bool {
        hasPreviousApp = false
        return false
    }

    @discardableResult
    public mutating func noteSwitchableWindowPresented(hasSwitchableWindows: Bool = true) -> RefreshEffects {
        self.hasSwitchableWindows = hasSwitchableWindows
        closedSwitchableWindow = false
        return refresh()
    }

    public mutating func noteSwitchableWindowClosed(hasRemainingSwitchableWindows: Bool) {
        self.hasSwitchableWindows = hasRemainingSwitchableWindows
        closedSwitchableWindow = true
    }

    /// Synchronizes all external AppKit flags before running a single `refresh()` evaluation so
    /// intermediate flag updates never prematurely consume `closedSwitchableWindow`.
    public mutating func refresh(
        hasSwitchableWindows: Bool,
        appHidden: Bool,
        alwaysShowsInDock: Bool,
        previousAppPresent: Bool
    ) -> RefreshEffects {
        self.hasSwitchableWindows = hasSwitchableWindows
        self.isAppHidden = appHidden
        self.alwaysShowsInDock = alwaysShowsInDock
        self.hasPreviousApp = previousAppPresent
        return refresh()
    }

    public mutating func refresh() -> RefreshEffects {
        // A close is reported in the turn that sees it or never: holds, hidden state, or open
        // windows clear it without notifying or returning focus later.
        let closed = closedSwitchableWindow
        closedSwitchableWindow = false
        let nextPolicy = targetPolicy
        policy = nextPolicy
        guard !hasSwitchableWindows, holds == 0, !isAppHidden else {
            return RefreshEffects(
                targetPolicy: nextPolicy, shouldReturnFocus: false, shouldNotifyLastWindowClosed: false)
        }
        let returnFocus = closed && hasPreviousApp
        if returnFocus {
            hasPreviousApp = false
        }
        return RefreshEffects(
            targetPolicy: nextPolicy, shouldReturnFocus: returnFocus, shouldNotifyLastWindowClosed: closed)
    }

    private var targetPolicy: ActivationPolicy {
        (alwaysShowsInDock || hasSwitchableWindows || holds > 0) ? .regular : .accessory
    }
}
