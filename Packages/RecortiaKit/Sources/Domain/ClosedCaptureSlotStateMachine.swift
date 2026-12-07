import Foundation

/// Metadata for the single document currently held by `ClosedCaptureSlotStateMachine`.
public struct ClosedCaptureSlotEntry<ID: Hashable & Sendable>: Hashable, Sendable {
    public let documentID: ID
    public let generation: UInt64
    public let deadline: Duration

    public init(documentID: ID, generation: UInt64, deadline: Duration) {
        self.documentID = documentID
        self.generation = generation
        self.deadline = deadline
    }
}

/// Result of closing an editor against `ClosedCaptureSlotStateMachine`.
public enum ClosedCaptureCloseOutcome<ID: Hashable & Sendable>: Hashable, Sendable {
    case ignoredAlreadyClosed
    case clearedWithoutKeeping(releasedID: ID?)
    case stored(generation: UInt64, deadline: Duration, releasedPreviousID: ID?)
}

/// Result of attempting to reopen the kept document from `ClosedCaptureSlotStateMachine`.
public enum ClosedCaptureTakeOutcome<ID: Hashable & Sendable>: Hashable, Sendable {
    case empty
    case expired(releasedID: ID)
    case reopened(ID)
}

/// Result of evaluating a scheduled expiry wakeup against `ClosedCaptureSlotStateMachine`.
public enum ClosedCaptureExpireOutcome<ID: Hashable & Sendable>: Hashable, Sendable {
    case ignore
    case resleep(remaining: Duration)
    case expired(releasedID: ID)
}

/// Pure-`Domain` explicit state machine for `ClosedCaptureSlot` (B-6): single memory-only slot,
/// fail-closed refusal when masking is pending/failed, monotonic deadline enforcement, and
/// generation-fenced expiry. Modeled 1:1 in `specs/tla/ClosedCaptureSlot.tla`.
public struct ClosedCaptureSlotStateMachine<ID: Hashable & Sendable>: Hashable, Sendable {
    public private(set) var entry: ClosedCaptureSlotEntry<ID>?
    public private(set) var generation: UInt64 = 0

    public init() {}

    public func isEmpty(at now: Duration) -> Bool {
        guard let entry else { return true }
        return now >= entry.deadline
    }

    public mutating func close(
        editorAlreadyClosed: Bool,
        keepsDocument: Bool,
        documentID: ID?,
        now: Duration,
        lifetime: Duration
    ) -> ClosedCaptureCloseOutcome<ID> {
        guard !editorAlreadyClosed else { return .ignoredAlreadyClosed }
        let previousID = entry?.documentID
        entry = nil
        guard keepsDocument, let documentID else {
            return .clearedWithoutKeeping(releasedID: previousID)
        }
        generation &+= 1
        let deadline = now + lifetime
        entry = ClosedCaptureSlotEntry(documentID: documentID, generation: generation, deadline: deadline)
        return .stored(generation: generation, deadline: deadline, releasedPreviousID: previousID)
    }

    public mutating func take(at now: Duration) -> ClosedCaptureTakeOutcome<ID> {
        guard let current = entry else { return .empty }
        entry = nil
        if now >= current.deadline {
            return .expired(releasedID: current.documentID)
        }
        return .reopened(current.documentID)
    }

    public mutating func evaluateExpiry(
        generation targetGeneration: UInt64,
        at now: Duration
    ) -> ClosedCaptureExpireOutcome<ID> {
        guard let current = entry, current.generation == targetGeneration else { return .ignore }
        if now < current.deadline {
            return .resleep(remaining: current.deadline - now)
        }
        entry = nil
        return .expired(releasedID: current.documentID)
    }

    public mutating func clear() -> ID? {
        let previousID = entry?.documentID
        entry = nil
        return previousID
    }
}
