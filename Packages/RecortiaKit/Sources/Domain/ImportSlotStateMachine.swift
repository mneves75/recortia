import Foundation

/// Explicit state of the shared single-slot image importer (IO-01).
public enum ImportSlotState<ID: Hashable & Sendable>: Hashable, Sendable {
    case idle
    case admitted(ID)
    case importing(ID)

    public var isActive: Bool { self != .idle }
}

/// Synchronous or asynchronous admission rejection from `ImportSlotStateMachine`.
public enum ImportSlotRejection: Error, Hashable, Sendable {
    case busy
    case cancelled
}

/// Side effect required when an import transitions out of `.importing`.
public enum ImportSlotEffect: Hashable, Sendable {
    case none
    case releaseDecodedAsset
}

/// Explicit events driving `ImportSlotStateMachine`.
public enum ImportSlotEvent<ID: Hashable & Sendable>: Hashable, Sendable {
    case admit(id: ID, isCancelled: Bool)
    case failAdmissionRead(id: ID)
    case release(id: ID)
    case beginImport(id: ID)
    case finishImport(id: ID, decodedAsset: Bool, isCancelled: Bool)
}

/// Explicit state/transition table for `ImageImporter`'s single read/decode slot.
///
/// Guarantees:
/// - At most one admission or in-flight decode owns the slot at a time (double-admit rejected).
/// - Stale/duplicate releases or releases during `.importing` never unlock an active slot.
/// - Task cancellation while reading/decoding does not free the slot until `finishImport`.
/// - Late decode completion after cancellation requests `.releaseDecodedAsset`.
public struct ImportSlotStateMachine<ID: Hashable & Sendable>: Hashable, Sendable {
    public private(set) var state: ImportSlotState<ID>

    public init(state: ImportSlotState<ID> = .idle) {
        self.state = state
    }

    public var isActive: Bool { state.isActive }

    public func ownsSlot(_ id: ID) -> Bool {
        state == .admitted(id) || state == .importing(id)
    }

    @discardableResult
    public mutating func apply(_ event: ImportSlotEvent<ID>) throws(ImportSlotRejection) -> ImportSlotEffect {
        switch (state, event) {
        case (_, .admit(_, isCancelled: true)):
            throw .cancelled
        case (.idle, .admit(let id, isCancelled: false)):
            state = .admitted(id)
            return .none
        case (.admitted, .admit), (.importing, .admit):
            throw .busy

        case (.admitted(let current), .failAdmissionRead(let id)) where current == id:
            state = .idle
            return .none
        case (_, .failAdmissionRead):
            return .none

        case (.admitted(let current), .release(let id)) where current == id:
            state = .idle
            return .none
        case (_, .release):
            return .none

        case (.admitted(let current), .beginImport(let id)) where current == id:
            state = .importing(id)
            return .none
        case (.idle, .beginImport):
            throw .cancelled
        case (.admitted, .beginImport), (.importing, .beginImport):
            throw .busy

        case (.importing(let current), .finishImport(let id, let decodedAsset, let isCancelled)) where current == id:
            state = .idle
            return (decodedAsset && isCancelled) ? .releaseDecodedAsset : .none
        case (_, .finishImport):
            return .none
        }
    }
}
