import Foundation

/// Pure state machine governing single-operation exclusivity, automatic batch coordination,
/// pre/post-commit cancellation, drag lease offers, and destination collision retries for
/// `ExportCoordinator` (FR-07, EXP-02, EXP-03, NET-01, RED-03).
///
/// Proved invariants (`specs/tla/ExportLifecycle.tla`):
/// - At most one export operation is active at any time.
/// - Canceling before `.committing` never reaches `.succeeded`.
/// - When idle, no active operation flags (`cancelRequested`, `awaitingDragReceiver`,
///   `hasDialog`) remain armed.
/// - Dialogs only wait during `.encoding`.
public struct ExportLifecycleStateMachine<ID: Hashable & Sendable>: Sendable, Equatable {
    public private(set) var operationID: UUID?
    public private(set) var operationDocumentID: ID?
    public private(set) var cancelRequested: Bool = false
    public private(set) var awaitingDragReceiver: Bool = false
    public private(set) var hasPendingDrag: Bool = false
    public private(set) var pendingDragDocumentID: ID?
    public private(set) var hasDialog: Bool = false

    public private(set) var batchActive: Bool = false
    public private(set) var batchDocumentID: ID?
    public private(set) var batchCancelRequested: Bool = false

    public private(set) var state: ExportState?

    public init() {}

    public var isOperationActive: Bool { operationID != nil }
    public var isCancelRequested: Bool { cancelRequested }

    public mutating func beginBatch(documentID: ID) -> Bool {
        guard !batchActive, operationID == nil else { return false }
        batchActive = true
        batchDocumentID = documentID
        batchCancelRequested = false
        return true
    }

    public mutating func endBatch() {
        batchActive = false
        batchDocumentID = nil
        batchCancelRequested = false
    }

    public mutating func beginOperation(id: UUID = UUID(), documentID: ID) -> Bool {
        guard operationID == nil else { return false }
        operationID = id
        operationDocumentID = documentID
        cancelRequested = false
        awaitingDragReceiver = false
        hasDialog = false
        state = .requested
        return true
    }

    public mutating func finishOperation(id: UUID) {
        guard operationID == id else { return }
        operationID = nil
        operationDocumentID = nil
        cancelRequested = false
        awaitingDragReceiver = false
        hasDialog = false
    }

    public mutating func apply(_ event: ExportEvent) throws {
        guard let current = state else {
            throw StateTransitionError(from: "nil", event: "\(event)")
        }
        state = try current.next(event)
    }

    public mutating func setDialogOpen(_ open: Bool) {
        guard operationID != nil else {
            hasDialog = false
            return
        }
        hasDialog = open
    }

    public mutating func beginDragOffer(documentID: ID) {
        guard operationID != nil else { return }
        awaitingDragReceiver = true
        hasPendingDrag = true
        pendingDragDocumentID = documentID
    }

    public mutating func finishDragOffer() {
        awaitingDragReceiver = false
        hasPendingDrag = false
        pendingDragDocumentID = nil
    }

    public mutating func requestCancelAll() -> Bool {
        if batchActive { batchCancelRequested = true }
        return requestCancelOperation()
    }

    public mutating func requestCancel(documentID: ID) -> Bool {
        if batchDocumentID == documentID { batchCancelRequested = true }
        guard operationDocumentID == documentID else { return false }
        return requestCancelOperation()
    }

    @discardableResult
    public mutating func requestCancelOperation() -> Bool {
        guard operationID != nil else { return false }
        cancelRequested = true
        return true
    }

    public mutating func invalidatePendingDrag(documentID: ID) -> Bool {
        guard pendingDragDocumentID == documentID, hasPendingDrag else { return false }
        hasPendingDrag = false
        pendingDragDocumentID = nil
        return true
    }

    public mutating func clearPendingDrag() {
        hasPendingDrag = false
        pendingDragDocumentID = nil
    }
}
