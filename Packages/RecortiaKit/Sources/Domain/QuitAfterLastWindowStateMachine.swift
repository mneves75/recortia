import Foundation

/// Decision returned by `QuitAfterLastWindowStateMachine`.
public enum QuitAfterLastWindowDecision: Equatable, Sendable {
    /// Keep running in the menu bar.
    case stay
    /// Decide again once the export or file opening in progress has finished.
    case wait
    /// Request normal termination, which still asks about unexported edits.
    case quit

    /// Keeping the app running or starting a capture cancels the quit. Otherwise an unfinished
    /// export, or an Open With request still opening files, is waited for so its result is
    /// reported (and its editors exist) before considering remaining windows.
    public static func decide(
        keepsRunningInMenuBar: Bool,
        isExporting: Bool,
        isOpeningFiles: Bool,
        hasUserWindow: Bool,
        isCapturing: Bool
    ) -> QuitAfterLastWindowDecision {
        if keepsRunningInMenuBar || isCapturing { return .stay }
        if isExporting || isOpeningFiles { return .wait }
        return hasUserWindow ? .stay : .quit
    }
}

/// Pure-`Domain` explicit state machine for `AppModel`'s quit-after-last-window decision token
/// and evaluation lifecycle (FR-01). Modeled 1:1 in `specs/tla/QuitAfterLastWindow.tla`.
public struct QuitAfterLastWindowStateMachine: Hashable, Sendable {
    public private(set) var decisionToken: UInt64 = 0
    public private(set) var waitingToken: UInt64?
    public private(set) var didRequestQuit = false

    public init() {}

    public mutating func onLastWindowClosed() -> UInt64 {
        decisionToken &+= 1
        waitingToken = nil
        didRequestQuit = false
        return decisionToken
    }

    public mutating func onCaptureStarted() {
        decisionToken &+= 1
        waitingToken = nil
        didRequestQuit = false
    }

    public mutating func evaluate(
        token: UInt64,
        keepsRunningInMenuBar: Bool,
        isExporting: Bool,
        isOpeningFiles: Bool,
        hasUserWindow: Bool,
        isCapturing: Bool
    ) -> QuitAfterLastWindowDecision? {
        guard token == decisionToken else { return nil }
        let decision = QuitAfterLastWindowDecision.decide(
            keepsRunningInMenuBar: keepsRunningInMenuBar,
            isExporting: isExporting,
            isOpeningFiles: isOpeningFiles,
            hasUserWindow: hasUserWindow,
            isCapturing: isCapturing)
        switch decision {
        case .wait:
            waitingToken = token
            didRequestQuit = false
        case .stay:
            decisionToken &+= 1
            waitingToken = nil
            didRequestQuit = false
        case .quit:
            decisionToken &+= 1
            waitingToken = nil
            didRequestQuit = true
        }
        return decision
    }
}
