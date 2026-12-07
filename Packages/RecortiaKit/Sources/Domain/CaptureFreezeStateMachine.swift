import Foundation

/// Phase of `CaptureFreezeStateMachine`.
public enum CaptureFreezePhase: Hashable, Sendable {
    case live
    case preparing
    case frozen
}

/// Decision returned by `CaptureFreezeStateMachine.toggle`.
public enum CaptureFreezeToggleOutcome: Hashable, Sendable {
    case ignoredIneligible
    case discarded
    case busy
    case permissionDenied
    case started(generation: UInt64, deadline: Duration)
}

/// Decision returned when an async display capture finishes for a freeze request.
public enum CaptureFreezeAcquireOutcome<DisplayID: Hashable & Sendable>: Hashable, Sendable {
    case ignoreStale
    case expired(displayID: DisplayID)
    case permissionDenied
    case displayChanged
    case frozen
}

/// Decision returned when checking the monotonic freeze deadline.
public enum CaptureFreezeExpiryOutcome<DisplayID: Hashable & Sendable>: Hashable, Sendable {
    case notActiveOrUnexpired(remaining: Duration?)
    case expired(displayID: DisplayID)
}

/// Decision returned when `CaptureCoordinator.commitSelection` checks freeze state.
public enum CaptureFreezeCommitOutcome<DisplayID: Hashable & Sendable>: Hashable, Sendable {
    case expired(displayID: DisplayID)
    case rejectPreparing
    case rejectDisplayMismatch
    case commitLive
    case commitFrozen
}

/// Pure-`Domain` explicit state machine for `CaptureCoordinator`'s frozen region selection
/// (FR-02, A-5, SEC-11): single-slot async display read lock (`readInFlight`), monotonic
/// deadline enforcement, generation fencing against stale reads/timers, and display/permission
/// invalidation. Modeled 1:1 in `specs/tla/CaptureFreeze.tla`.
public struct CaptureFreezeStateMachine<
    RequestID: Hashable & Sendable,
    DisplayID: Hashable & Sendable
>: Hashable, Sendable {
    public private(set) var phase: CaptureFreezePhase = .live
    public private(set) var generation: UInt64 = 0
    public private(set) var activeGeneration: UInt64 = 0
    public private(set) var requestID: RequestID?
    public private(set) var displayID: DisplayID?
    public private(set) var deadline: Duration?
    public private(set) var readInFlight = false
    public private(set) var hasCommittedFrame = false

    public init() {}

    public mutating func toggle(
        canFreeze: Bool,
        displayMatches: Bool,
        permissionGranted: Bool,
        requestID: RequestID,
        displayID: DisplayID,
        now: Duration,
        lifetime: Duration
    ) -> CaptureFreezeToggleOutcome {
        guard canFreeze else { return .ignoredIneligible }
        if phase != .live {
            discard()
            return .discarded
        }
        guard !readInFlight else { return .busy }
        guard displayMatches else { return .ignoredIneligible }
        guard permissionGranted else { return .permissionDenied }

        generation &+= 1
        activeGeneration = generation
        phase = .preparing
        self.requestID = requestID
        self.displayID = displayID
        let newDeadline = now + lifetime
        deadline = newDeadline
        readInFlight = true
        return .started(generation: generation, deadline: newDeadline)
    }

    public mutating func finishReadUnwind() {
        readInFlight = false
    }

    public mutating func acceptAcquiredFrame(
        generation targetGeneration: UInt64,
        requestID targetRequestID: RequestID,
        displayID targetDisplayID: DisplayID,
        now: Duration,
        permissionGranted: Bool,
        displayMatches: Bool
    ) -> CaptureFreezeAcquireOutcome<DisplayID> {
        guard phase == .preparing,
            activeGeneration == targetGeneration,
            requestID == targetRequestID,
            displayID == targetDisplayID
        else {
            return .ignoreStale
        }
        if let deadline, now >= deadline {
            discard()
            if !permissionGranted { return .permissionDenied }
            if !displayMatches { return .displayChanged }
            return .expired(displayID: targetDisplayID)
        }
        guard permissionGranted else {
            discard()
            return .permissionDenied
        }
        guard displayMatches else {
            discard()
            return .displayChanged
        }
        phase = .frozen
        return .frozen
    }

    public mutating func checkExpiry(
        generation targetGeneration: UInt64? = nil,
        now: Duration
    ) -> CaptureFreezeExpiryOutcome<DisplayID> {
        guard phase != .live, let deadline, let displayID else {
            return .notActiveOrUnexpired(remaining: nil)
        }
        if let targetGeneration, targetGeneration != activeGeneration {
            return .notActiveOrUnexpired(remaining: nil)
        }
        if now < deadline {
            return .notActiveOrUnexpired(remaining: deadline - now)
        }
        discard()
        return .expired(displayID: displayID)
    }

    public mutating func commit(
        requestID targetRequestID: RequestID,
        targetDisplayID: DisplayID?,
        now: Duration
    ) -> CaptureFreezeCommitOutcome<DisplayID> {
        if phase != .live, let deadline, let displayID, now >= deadline {
            discard()
            return .expired(displayID: displayID)
        }
        switch phase {
        case .live:
            hasCommittedFrame = false
            return .commitLive
        case .preparing:
            return .rejectPreparing
        case .frozen:
            guard requestID == targetRequestID, let targetDisplayID, targetDisplayID == displayID else {
                return .rejectDisplayMismatch
            }
            clearActiveState()
            hasCommittedFrame = true
            return .commitFrozen
        }
    }

    @discardableResult
    public mutating func consumeCommitted() -> Bool {
        guard hasCommittedFrame else { return false }
        hasCommittedFrame = false
        return true
    }

    public mutating func discard() {
        clearActiveState()
    }

    public mutating func resetAll() {
        clearActiveState()
        hasCommittedFrame = false
    }

    private mutating func clearActiveState() {
        phase = .live
        activeGeneration = 0
        requestID = nil
        displayID = nil
        deadline = nil
    }
}
