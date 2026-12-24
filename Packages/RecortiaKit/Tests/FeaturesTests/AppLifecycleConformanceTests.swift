import Domain
import Testing

/// The app target has no unit tests, so these two machines are driven as values. Each run below does
/// with an answer what `AppPresence` and `AppModel` do with it.
@Suite("The Dock presence and the quit decision follow their specs (FR-01)")
@MainActor
struct AppLifecycleConformanceTests {
    @Test("Whatever happens to the windows is a step of AppPresenceLifecycle.tla")
    func presence() async throws {
        try await SpecTrace.explore(
            PresenceRun(), against: "AppPresenceLifecycle", actions: Set(PresenceRun.Move.allCases.map(\.rawValue)))
    }

    @Test("Whatever happens around the last window is a step of QuitAfterLastWindow.tla")
    func quitting() async throws {
        try await SpecTrace.explore(
            QuitRun(), against: "QuitAfterLastWindow",
            actions: [
                "SetStays", "SetBusy", "OpenWindow", "EndCapture", "CloseLast", "StartCapture", "Decide",
                "LateDecide", "Decline",
            ])
    }
}

private struct PresenceRun: SpecSystem {
    enum Move: String, CaseIterable {
        case open = "Open"
        case close = "Close"
        case capture = "Capture"
        case endCapture = "EndCapture"
        case hide = "Hide"
        case unhide = "Unhide"
        case refresh = "Refresh"
    }

    private var machine = AppPresenceStateMachine()
    private var windows = 0
    private var held = 0
    private var isHidden = false
    private var isDue = false
    private var isPresent = false
    private var hasReported = false

    var state: [String: AnyHashable] {
        [
            "windows": windows, "held": held, "capturing": machine.isHeld, "hidden": isHidden, "due": isDue,
            "present": isPresent, "reported": hasReported,
        ]
    }
    var place: AnyHashable { [state, machine] as [AnyHashable] }

    var moves: [Move] {
        Move.allCases.filter {
            switch $0 {
            case .open: !machine.isHeld && !isHidden && windows < 2
            case .close: windows > 0
            case .capture: !machine.isHeld
            case .endCapture: machine.isHeld
            case .hide: !isHidden
            case .unhide: isHidden
            case .refresh: isDue
            }
        }
    }

    mutating func make(_ move: Move) -> [SpecStep] {
        switch move {
        case .open: (windows, isPresent) = (windows + 1, true)
        case .close:
            machine.windowClosed()
            (windows, isDue) = (windows - 1, true)
        case .capture:
            machine.beginHold()
            (held, windows) = (windows, 0)
        case .endCapture:
            machine.endHold()
            (windows, held, isDue) = (held, 0, true)
        case .hide: isHidden = true
        case .unhide: (isHidden, isDue) = (false, true)
        case .refresh:
            (isDue, hasReported) = (false, false)
            switch machine.refresh(hasWindow: windows > 0 && !isHidden, isHidden: isHidden) {
            case .present: isPresent = true
            case .unchanged: break
            case .gone(let lastClosed): (isPresent, hasReported) = (false, lastClosed)
            }
        }
        return [SpecStep(move.rawValue)]
    }
}

private struct QuitRun: SpecSystem {
    enum Move: Hashable {
        case setStays(Bool), setBusy(Bool), openWindow, endCapture, closeLast, startCapture
        case decide, lateDecide, decline
    }

    private var machine = QuitAfterLastWindowStateMachine()
    private var stays = false
    private var isBusy = false
    private var isCapturing = false
    private var hasWindow = false
    /// A close whose decision no longer counts, but can still be asked for.
    private var late: UInt64?
    private var quits = false

    var state: [String: AnyHashable] {
        [
            "stays": stays, "busy": isBusy, "capturing": isCapturing, "window": hasWindow,
            "open": machine.openClose != nil, "late": late != nil, "quits": quits,
        ]
    }

    var moves: [Move] {
        var moves: [Move] = [.setStays(!stays), .setBusy(!isBusy), .openWindow, .endCapture, .startCapture]
        if hasWindow { moves.append(.closeLast) }
        if machine.openClose != nil { moves.append(.decide) }
        if late != nil { moves.append(.lateDecide) }
        if quits { moves.append(.decline) }
        return moves
    }

    mutating func make(_ move: Move) throws -> [SpecStep] {
        switch move {
        case .setStays(let on):
            stays = on
            return [SpecStep("SetStays", on)]
        case .setBusy(let on):
            isBusy = on
            return [SpecStep("SetBusy", on)]
        case .openWindow:
            hasWindow = true
            return [SpecStep("OpenWindow")]
        case .endCapture:
            isCapturing = false
            return [SpecStep("EndCapture")]
        case .closeLast:
            hasWindow = false
            late = machine.openClose ?? late
            _ = machine.lastWindowClosed()
            return [SpecStep("CloseLast")]
        case .startCapture:
            isCapturing = true
            late = machine.openClose ?? late
            machine.captureStarted()
            return [SpecStep("StartCapture")]
        case .decide:
            let decision = decide(try #require(machine.openClose))
            if decision != .wait { quits = decision == .quit }
            return [SpecStep("Decide")]
        case .lateDecide:
            if decide(try #require(late)) == .quit { quits = true }
            late = nil
            return [SpecStep("LateDecide")]
        case .decline:
            quits = false
            return [SpecStep("Decline")]
        }
    }

    private mutating func decide(_ close: UInt64) -> QuitAfterLastWindowStateMachine.Decision {
        machine.decide(
            close: close, keepsRunning: stays, isBusy: isBusy, hasWindow: hasWindow, isCapturing: isCapturing)
    }
}
