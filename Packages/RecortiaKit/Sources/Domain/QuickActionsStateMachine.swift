import Foundation

/// Phase of `QuickActionsStateMachine`'s single-capture slot.
public enum QuickActionsPhase: Hashable, Sendable {
    case empty
    case holding
    case shown
}

/// Evaluation of an auto-dismiss timer wakeup in `QuickActionsStateMachine`.
public enum QuickActionsTimerOutcome: Hashable, Sendable {
    case ignore
    case resleep(remaining: Duration)
    case expire
}

/// Pure-`Domain` explicit state machine for `QuickActionsModel` (B-1, ADR-009): single-capture
/// slot, batch holding vs shown, hover/preview/action timer pause, monotonic expiry, preview and
/// OCR task unwind fencing, and asset release vs editor handoff.
/// Modeled 1:1 in `specs/tla/QuickActionsLifecycle.tla`.
public struct QuickActionsStateMachine<
    CaptureID: Hashable & Sendable,
    DocumentID: Hashable & Sendable,
    RequestID: Hashable & Sendable
>: Hashable, Sendable {
    public private(set) var phase: QuickActionsPhase = .empty
    public private(set) var captureID: CaptureID?
    public private(set) var documentID: DocumentID?
    public private(set) var preparingAutomaticPin = false
    public private(set) var isActing = false
    public private(set) var isPointerInside = false
    public private(set) var isPointerInsidePreview = false
    public private(set) var isPreviewKey = false
    public private(set) var previewRequestID: RequestID?
    public private(set) var hasExpandedPreview = false
    public private(set) var previewTaskInFlight = false
    public private(set) var textCopyRequestID: RequestID?
    public private(set) var textCopyTaskInFlight = false
    public private(set) var timerGeneration: UInt64 = 0
    public private(set) var timerDeadline: Duration?

    public init() {}

    public var isShown: Bool { phase == .shown }

    public var canOpenPreview: Bool {
        isShown && !isActing && !previewTaskInFlight && !hasExpandedPreview
    }

    public var canCopyText: Bool {
        isShown && !isActing && !textCopyTaskInFlight
    }

    public var canExpire: Bool {
        isShown && !isActing && !isPointerInside && !isPointerInsidePreview && !isPreviewKey
            && previewRequestID == nil
    }

    public func isHeld(_ id: CaptureID) -> Bool {
        captureID == id
    }

    @discardableResult
    public mutating func hold(
        captureID: CaptureID,
        documentID: DocumentID,
        preparingAutomaticPin: Bool
    ) -> DocumentID? {
        let released = discard()
        phase = .holding
        self.captureID = captureID
        self.documentID = documentID
        self.preparingAutomaticPin = preparingAutomaticPin
        return released
    }

    @discardableResult
    public mutating func markShown(captureID id: CaptureID) -> Bool {
        guard phase == .holding, captureID == id else { return false }
        phase = .shown
        preparingAutomaticPin = false
        return true
    }

    @discardableResult
    public mutating func discard() -> DocumentID? {
        guard let previous = documentID else { return nil }
        resetCaptureState()
        return previous
    }

    @discardableResult
    public mutating func discardIfCurrent(_ id: CaptureID) -> DocumentID? {
        guard captureID == id else { return nil }
        return discard()
    }

    public mutating func openInEditor() -> DocumentID? {
        guard isShown, let currentDoc = documentID else { return nil }
        resetCaptureState()
        return currentDoc
    }

    @discardableResult
    public mutating func setPointerInside(_ inside: Bool) -> Bool {
        guard isPointerInside != inside, captureID != nil else { return false }
        isPointerInside = inside
        return true
    }

    @discardableResult
    public mutating func setPointerInsidePreview(_ inside: Bool) -> Bool {
        guard isPointerInsidePreview != inside, hasExpandedPreview else { return false }
        isPointerInsidePreview = inside
        return true
    }

    @discardableResult
    public mutating func setPreviewKey(_ key: Bool) -> Bool {
        guard isPreviewKey != key, hasExpandedPreview else { return false }
        isPreviewKey = key
        return true
    }

    public mutating func beginAction() -> CaptureID? {
        guard isShown, !isActing, let id = captureID else { return nil }
        isActing = true
        invalidateTimer()
        return id
    }

    @discardableResult
    public mutating func endAction(captureID id: CaptureID, finished: Bool) -> Bool {
        guard captureID == id else { return false }
        isActing = false
        if finished {
            _ = discard()
        }
        return true
    }

    public mutating func beginTextCopy(requestID: RequestID) -> CaptureID? {
        guard !textCopyTaskInFlight, let id = beginAction() else { return nil }
        textCopyRequestID = requestID
        textCopyTaskInFlight = true
        return id
    }

    @discardableResult
    public mutating func cancelTextCopy() -> Bool {
        guard textCopyRequestID != nil else { return false }
        textCopyRequestID = nil
        isActing = false
        return true
    }

    public mutating func finishTextCopyUnwind(requestID: RequestID, captureID id: CaptureID) -> Bool {
        textCopyTaskInFlight = false
        guard textCopyRequestID == requestID else { return false }
        textCopyRequestID = nil
        return endAction(captureID: id, finished: false)
    }

    public func acceptsTextCopyCompletion(
        requestID: RequestID,
        captureID id: CaptureID,
        taskCancelled: Bool
    ) -> Bool {
        !taskCancelled && textCopyRequestID == requestID && captureID == id
    }

    public mutating func beginPreview(requestID: RequestID) -> CaptureID? {
        guard canOpenPreview, let id = captureID else { return nil }
        previewRequestID = requestID
        previewTaskInFlight = true
        invalidateTimer()
        return id
    }

    public mutating func finishPreviewUnwind(
        requestID: RequestID,
        captureID id: CaptureID,
        succeeded: Bool
    ) -> Bool {
        previewTaskInFlight = false
        guard previewRequestID == requestID, captureID == id else { return false }
        previewRequestID = nil
        if succeeded {
            hasExpandedPreview = true
        }
        return true
    }

    @discardableResult
    public mutating func closePreview() -> Bool {
        guard previewRequestID != nil || hasExpandedPreview else { return false }
        previewRequestID = nil
        hasExpandedPreview = false
        isPointerInsidePreview = false
        isPreviewKey = false
        return true
    }

    public mutating func armTimer(
        now: Duration,
        timeout: Duration?
    ) -> (generation: UInt64, deadline: Duration, captureID: CaptureID)? {
        invalidateTimer()
        guard canExpire, let id = captureID, let timeout, timeout > .zero else { return nil }
        let deadline = now + timeout
        timerDeadline = deadline
        return (timerGeneration, deadline, id)
    }

    public mutating func evaluateTimer(
        generation: UInt64,
        captureID id: CaptureID,
        now: Duration
    ) -> QuickActionsTimerOutcome {
        guard timerGeneration == generation, captureID == id, canExpire, let deadline = timerDeadline else {
            return .ignore
        }
        if now < deadline {
            return .resleep(remaining: deadline - now)
        }
        return .expire
    }

    private mutating func invalidateTimer() {
        timerGeneration &+= 1
        timerDeadline = nil
    }

    private mutating func resetCaptureState() {
        phase = .empty
        captureID = nil
        documentID = nil
        preparingAutomaticPin = false
        isActing = false
        isPointerInside = false
        isPointerInsidePreview = false
        isPreviewKey = false
        previewRequestID = nil
        hasExpandedPreview = false
        textCopyRequestID = nil
        invalidateTimer()
    }
}
