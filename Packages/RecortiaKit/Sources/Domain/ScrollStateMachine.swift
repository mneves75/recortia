import Foundation

/// How an automatic scroll step settles after its `step` call returns.
public enum ScrollAutoStepResolution: Hashable, Sendable {
    case ignore
    case disableAutomatic
    case rescheduleAfterPauseResume
    case applyOutcome
}

/// Deferred finish waiting for an in-flight `stitcher.append` to settle.
public struct ScrollPendingFinish: Hashable, Sendable {
    public var partial: ScrollPartialReason?
    public var event: ScrollEvent

    public init(partial: ScrollPartialReason?, event: ScrollEvent) {
        self.partial = partial
        self.event = event
    }
}

/// How `requestFinish` transitioned relative to an in-flight append and active stream.
public enum ScrollFinishDisposition: Hashable, Sendable {
    case alreadyPending
    case deferred(stopStream: Bool)
    case immediate(stopStream: Bool)
}

/// Explicit state/transition table for `ScrollSessionModel` lifecycle, pause-epoch fencing,
/// pending-finish settling, auto-scroll gating, and review Accept/Discard mutual exclusion.
public struct ScrollSessionStateMachine<ID: Hashable & Sendable>: Hashable, Sendable {
    public private(set) var phase: ScrollState = .idle
    public private(set) var sessionID: ID?
    public private(set) var streamStarted = false
    public private(set) var streamOwner: ID?
    public private(set) var isAutomaticMode = false
    public private(set) var appendInFlight = false
    public private(set) var pauseEpoch: UInt64 = 0
    public private(set) var autoStepOwner: ID?
    public private(set) var pendingFinish: ScrollPendingFinish?
    public private(set) var acceptingSession: ID?
    public private(set) var previewReady = false
    public private(set) var assemblyFailed = false

    public init() {}

    public var isPaused: Bool {
        if case .paused = phase { return true }
        return false
    }

    public var canBegin: Bool { phase == .idle || !phase.isActive }

    public var canAccept: Bool {
        phase == .reviewing && previewReady && acceptingSession == nil && !assemblyFailed
    }

    public var canDiscard: Bool {
        phase == .reviewing && acceptingSession == nil
    }

    public var isPreparingPreview: Bool {
        phase == .reviewing && !previewReady && !assemblyFailed
    }

    @discardableResult
    public mutating func prepareBeginReset() -> Bool {
        guard canBegin else { return false }
        if phase != .idle {
            apply(.reset)
        }
        resetProgress()
        return true
    }

    @discardableResult
    public mutating func beginSession(id: ID) -> Bool {
        guard phase == .idle else { return false }
        sessionID = id
        apply(.begin)
        return true
    }

    @discardableResult
    public mutating func chooseTarget(isAutomatic: Bool) -> Bool {
        guard phase == .selecting else { return false }
        isAutomaticMode = isAutomatic
        apply(.targetChosen)
        return true
    }

    @discardableResult
    public mutating func startCollection() -> Bool {
        guard phase == .armed, sessionID != nil else { return false }
        apply(.start)
        return true
    }

    public mutating func setStreamOwner(_ id: ID) {
        streamOwner = id
    }

    public mutating func markStreamStarted() {
        streamStarted = true
    }

    /// Stops a late-starting stream only when `id` still owns the frame source.
    public mutating func releaseLateStreamStartIfOwner(_ id: ID) -> Bool {
        guard streamOwner == id else { return false }
        streamOwner = nil
        streamStarted = false
        return true
    }

    public mutating func pause() -> Bool {
        guard phase == .collecting, pendingFinish == nil else { return false }
        pauseEpoch &+= 1
        apply(.pause(.userPaused))
        return true
    }

    public mutating func pauseAmbiguous(_ reason: ScrollPauseReason) -> Bool {
        guard phase == .collecting else { return false }
        apply(.pause(reason))
        return true
    }

    public mutating func resume() -> Bool {
        guard isPaused, pendingFinish == nil else { return false }
        pauseEpoch &+= 1
        apply(.resume)
        return true
    }

    public mutating func beginAppend() {
        appendInFlight = true
    }

    public mutating func finishAppend(for id: ID) {
        if sessionID == id {
            appendInFlight = false
        }
    }

    public mutating func fallbackToManual() {
        isAutomaticMode = false
    }

    public func canStartAutoStep(
        for id: ID, automaticScrollingEnabled: Bool, accessibilityTrusted: Bool
    ) -> Bool {
        sessionID == id && phase == .collecting && pendingFinish == nil && isAutomaticMode && autoStepOwner != id
            && automaticScrollingEnabled && accessibilityTrusted
    }

    public mutating func beginAutoStep(
        for id: ID, automaticScrollingEnabled: Bool, accessibilityTrusted: Bool
    ) -> UInt64? {
        guard
            canStartAutoStep(
                for: id, automaticScrollingEnabled: automaticScrollingEnabled,
                accessibilityTrusted: accessibilityTrusted)
        else { return nil }
        autoStepOwner = id
        return pauseEpoch
    }

    public mutating func completeAutoStep(
        for id: ID, startedEpoch: UInt64, automaticScrollingEnabled: Bool
    ) -> ScrollAutoStepResolution {
        if autoStepOwner == id { autoStepOwner = nil }
        guard sessionID == id, phase == .collecting, pendingFinish == nil, isAutomaticMode else {
            return .ignore
        }
        guard automaticScrollingEnabled else {
            isAutomaticMode = false
            return .disableAutomatic
        }
        if pauseEpoch != startedEpoch {
            return .rescheduleAfterPauseResume
        }
        return .applyOutcome
    }

    public mutating func requestFinish(partial: ScrollPartialReason?, event: ScrollEvent) -> ScrollFinishDisposition {
        guard pendingFinish == nil else { return .alreadyPending }
        let shouldStopStream = stopStreamTransition()
        if appendInFlight {
            pendingFinish = ScrollPendingFinish(partial: partial, event: event)
            return .deferred(stopStream: shouldStopStream)
        }
        return .immediate(stopStream: shouldStopStream)
    }

    public mutating func consumePendingFinish() -> ScrollPendingFinish? {
        defer { pendingFinish = nil }
        return pendingFinish
    }

    /// Transitions to `.reviewing` when frames exist, or `.failed(.noFrames)` when empty.
    @discardableResult
    public mutating func completeFinish(event: ScrollEvent, acceptedFrameCount: Int) -> Bool {
        apply(event)
        guard acceptedFrameCount > 0 else {
            apply(.fail(.noFrames))
            sessionID = nil
            return false
        }
        guard phase == .reviewing else { return false }
        return true
    }

    public mutating func markPreviewReady(for id: ID) -> Bool {
        guard sessionID == id, phase == .reviewing else { return false }
        previewReady = true
        return true
    }

    public mutating func markAssemblyFailed(for id: ID) -> Bool {
        guard sessionID == id else { return false }
        assemblyFailed = true
        return true
    }

    public mutating func clearAssemblyFailed() {
        assemblyFailed = false
    }

    public mutating func beginAccept() -> ID? {
        guard canAccept, let id = sessionID else { return nil }
        acceptingSession = id
        return id
    }

    public mutating func clearAccepting(for id: ID) {
        if acceptingSession == id { acceptingSession = nil }
    }

    @discardableResult
    public mutating func completeAccept(for id: ID, succeeded: Bool) -> Bool {
        if acceptingSession == id { acceptingSession = nil }
        guard succeeded, sessionID == id, phase == .reviewing else { return false }
        apply(.accept)
        previewReady = false
        sessionID = nil
        return true
    }

    /// Refuses Discard while an Accept is assembling (`acceptingSession != nil`).
    @discardableResult
    public mutating func discard() -> (canceled: Bool, stopStream: Bool) {
        guard acceptingSession == nil else { return (false, false) }
        return cancel()
    }

    @discardableResult
    public mutating func cancel() -> (canceled: Bool, stopStream: Bool) {
        guard phase.isActive else { return (false, false) }
        let shouldStopStream = tearDown()
        apply(.cancel)
        return (true, shouldStopStream)
    }

    @discardableResult
    public mutating func cancelForSleep() -> (canceled: Bool, stopStream: Bool) {
        switch phase {
        case .selecting, .armed, .collecting, .paused:
            let shouldStopStream = tearDown()
            apply(.cancel)
            return (true, shouldStopStream)
        default:
            return (false, false)
        }
    }

    @discardableResult
    public mutating func interrupt(because failure: ScrollFailure) -> (failed: Bool, stopStream: Bool) {
        switch phase {
        case .selecting, .armed, .collecting, .paused:
            let shouldStopStream = tearDown()
            apply(.fail(failure))
            return (true, shouldStopStream)
        default:
            return (false, false)
        }
    }

    @discardableResult
    public mutating func targetLost() -> (failed: Bool, stopStream: Bool) {
        switch phase {
        case .armed, .collecting, .paused:
            let shouldStopStream = tearDown()
            apply(.targetLost)
            return (true, shouldStopStream)
        default:
            return (false, false)
        }
    }

    private mutating func tearDown() -> Bool {
        pendingFinish = nil
        appendInFlight = false
        let shouldStopStream = stopStreamTransition()
        resetProgress()
        sessionID = nil
        return shouldStopStream
    }

    private mutating func stopStreamTransition() -> Bool {
        if streamStarted || phase == .collecting || isPaused {
            streamStarted = false
            return true
        }
        return false
    }

    public mutating func resetProgress() {
        pendingFinish = nil
        acceptingSession = nil
        appendInFlight = false
        previewReady = false
        assemblyFailed = false
    }

    private mutating func apply(_ event: ScrollEvent) {
        if let next = try? phase.next(event) {
            phase = next
        }
    }
}
