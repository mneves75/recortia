import Foundation

/// Synchronous capture routing decision (`CaptureFollowUp` in `Features`).
public enum CaptureFollowUpRoute: Hashable, Sendable {
    case editor(masksSensitiveText: Bool)
    case quickActions
    case pin
    case recognizeText

    public static func decide(
        isEditPurpose: Bool, afterCapture: AfterCapture, autoRedactsSensitiveText: Bool, forcesMasking: Bool = false
    ) -> CaptureFollowUpRoute {
        guard isEditPurpose else { return .recognizeText }
        if forcesMasking || autoRedactsSensitiveText {
            return .editor(masksSensitiveText: true)
        }
        switch afterCapture {
        case .openEditor: return .editor(masksSensitiveText: false)
        case .showQuickActions: return .quickActions
        case .pin: return .pin
        }
    }
}

/// Automatic sensitive-text masking phase for a capture document.
public enum AutoMaskingPhase: Hashable, Sendable {
    case none
    case pending
    case done
    case failed

    public var allowsManualExport: Bool { self != .pending }
    public var allowsAutomaticBatch: Bool { self == .none || self == .done }
    public var keepsClosedCapture: Bool { self != .pending && self != .failed }
}

/// Lifecycle state of a capture's automatic export batch.
public enum AutomaticBatchPhase: Hashable, Sendable {
    case idle
    case waitingMask
    case ready(baseline: RequestIdentity)
    case completed
    case skipped
}

/// Destination that owns surfacing a confirmed automatic upload receipt.
public enum UploadReceiptOwner: Hashable, Sendable {
    case editorNotice
    case quickActionsThumbnail
    case pinWindow
    case appAlert
}

/// Explicit state machine coordinating capture follow-up, automatic masking, batch baseline freezing,
/// and upload-receipt ownership.
public struct CaptureMaskExportStateMachine: Hashable, Sendable {
    public private(set) var route: CaptureFollowUpRoute?
    public private(set) var masking: AutoMaskingPhase = .none
    public private(set) var batch: AutomaticBatchPhase = .idle
    public private(set) var editorOpen = false
    public private(set) var maskingNoticeActive = false
    public private(set) var quickActionsHoldsLink = false
    public private(set) var pinHoldsLink = false

    public init() {}

    public mutating func startCapture(
        isEditPurpose: Bool, afterCapture: AfterCapture, autoRedactsSensitiveText: Bool, forcesMasking: Bool,
        hasAutomaticBatch: Bool, initialIdentity: RequestIdentity
    ) {
        let decided = CaptureFollowUpRoute.decide(
            isEditPurpose: isEditPurpose, afterCapture: afterCapture,
            autoRedactsSensitiveText: autoRedactsSensitiveText, forcesMasking: forcesMasking)
        route = decided
        maskingNoticeActive = false
        quickActionsHoldsLink = false
        pinHoldsLink = false
        switch decided {
        case .editor(let masks):
            editorOpen = true
            masking = masks ? .pending : .none
            if hasAutomaticBatch {
                batch = masks ? .waitingMask : .ready(baseline: initialIdentity)
            } else {
                batch = .idle
            }
        case .quickActions, .pin:
            editorOpen = false
            masking = .none
            batch = hasAutomaticBatch ? .ready(baseline: initialIdentity) : .idle
        case .recognizeText:
            editorOpen = false
            masking = .none
            batch = .idle
        }
    }

    public mutating func settleMasking(succeeded: Bool, settledIdentity: RequestIdentity) {
        guard masking == .pending else { return }
        if succeeded {
            masking = .done
            maskingNoticeActive = editorOpen
            if batch == .waitingMask {
                batch = .ready(baseline: settledIdentity)
            }
        } else {
            masking = .failed
            if batch == .waitingMask {
                batch = .skipped
            }
        }
    }

    public func admitsManualExport() -> Bool {
        masking.allowsManualExport
    }

    public mutating func closeEditor() {
        editorOpen = false
        maskingNoticeActive = false
        if masking == .pending {
            masking = .failed
            if batch == .waitingMask {
                batch = .skipped
            }
        }
    }

    public mutating func dismissMaskingNotice() {
        maskingNoticeActive = false
    }

    /// Executes the automatic batch only when masking is not pending/failed and `liveIdentity`
    /// still matches the frozen baseline (e.g., an Undo after masking invalidates the batch).
    public mutating func executeAutomaticBatch(liveIdentity: RequestIdentity?) -> Bool {
        guard case .ready(let baseline) = batch else { return false }
        guard masking.allowsAutomaticBatch, let liveIdentity, liveIdentity == baseline else {
            batch = .skipped
            return false
        }
        batch = .completed
        return true
    }

    public mutating func setSurfaceLinkOwnership(quickActions: Bool, pin: Bool) {
        quickActionsHoldsLink = quickActions
        pinHoldsLink = pin
    }

    /// Routes a confirmed upload receipt so it is never silently dropped and never overwrites an
    /// active masking-count notice in the editor.
    public func routeConfirmedUploadReceipt() -> UploadReceiptOwner {
        if editorOpen {
            return maskingNoticeActive ? .appAlert : .editorNotice
        }
        if quickActionsHoldsLink {
            return .quickActionsThumbnail
        }
        if pinHoldsLink {
            return .pinWindow
        }
        return .appAlert
    }
}

/// Errors enforced by `PinSlotStateMachine`.
public enum PinSlotError: Error, Hashable, Sendable {
    case limitReached
    case memoryBudgetExceeded
}

/// Pure-`Domain` metadata record for one open pin.
public struct PinSlotRecord<PinID: Hashable & Sendable, DocumentID: Hashable & Sendable>: Hashable, Sendable {
    public let id: PinID
    public let sourceDocumentID: DocumentID?
    public let privacyEpoch: UInt64
    public let exportID: DocumentID?
    public let pixelCount: Int
    public let hasUploadedURL: Bool
    public var keepsOnTop: Bool
    public var isClickThrough: Bool

    public init(
        id: PinID, sourceDocumentID: DocumentID?, privacyEpoch: UInt64, exportID: DocumentID?,
        pixelCount: Int, hasUploadedURL: Bool, keepsOnTop: Bool = false, isClickThrough: Bool = false
    ) {
        self.id = id
        self.sourceDocumentID = sourceDocumentID
        self.privacyEpoch = privacyEpoch
        self.exportID = exportID
        self.pixelCount = pixelCount
        self.hasUploadedURL = hasUploadedURL
        self.keepsOnTop = keepsOnTop
        self.isClickThrough = isClickThrough
    }
}

/// Snapshot captured before suspending on `registerSanitized` in `PinsModel.reopenSession`.
public struct PinReopenTicket<PinID: Hashable & Sendable, DocumentID: Hashable & Sendable>: Hashable, Sendable {
    public let pinID: PinID
    public let generation: UInt64
    public let privacyEpoch: UInt64
    public let exportID: DocumentID?

    public init(pinID: PinID, generation: UInt64, privacyEpoch: UInt64, exportID: DocumentID?) {
        self.pinID = pinID
        self.generation = generation
        self.privacyEpoch = privacyEpoch
        self.exportID = exportID
    }
}

/// Explicit state/transition table for `PinsModel`: slot reservation, memory budget, privacy-epoch
/// invalidation, `closeAll` generation fencing, click-through invariants, and reopen TOCTOU checks.
public struct PinSlotStateMachine<PinID: Hashable & Sendable, DocumentID: Hashable & Sendable>: Hashable, Sendable {
    public typealias Record = PinSlotRecord<PinID, DocumentID>
    public typealias Ticket = PinReopenTicket<PinID, DocumentID>

    public private(set) var records: [Record] = []
    public private(set) var pendingRenders = 0
    public private(set) var requestGeneration: UInt64 = 0
    public let maxPins: Int
    public let maxTotalPixels: Int

    public init(maxPins: Int = PinLimits.maxPins, maxTotalPixels: Int = PinLimits.maxTotalPixels) {
        self.maxPins = maxPins
        self.maxTotalPixels = maxTotalPixels
    }

    public var canAddPin: Bool { records.count + pendingRenders < maxPins }

    public var retainedPixelCount: Int { records.reduce(0) { $0 + $1.pixelCount } }

    public var hasClickThroughPin: Bool { records.contains(where: \.isClickThrough) }

    public mutating func beginRenderReservation() -> UInt64? {
        guard canAddPin else { return nil }
        pendingRenders += 1
        return requestGeneration
    }

    public mutating func endRenderReservation() {
        if pendingRenders > 0 { pendingRenders -= 1 }
    }

    public func isRenderGenerationCurrent(_ generation: UInt64) -> Bool {
        generation == requestGeneration
    }

    public mutating func insert(
        id: PinID, sourceDocumentID: DocumentID?, privacyEpoch: UInt64, exportID: DocumentID?,
        pixelWidth: Int, pixelHeight: Int, hasUploadedURL: Bool
    ) throws(PinSlotError) {
        guard records.count < maxPins else { throw .limitReached }
        guard pixelWidth > 0, pixelHeight > 0 else { throw .memoryBudgetExceeded }
        let (pixels, mulOverflow) = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        let (nextRetained, addOverflow) = retainedPixelCount.addingReportingOverflow(pixels)
        guard !mulOverflow, !addOverflow, nextRetained <= maxTotalPixels else {
            throw .memoryBudgetExceeded
        }
        records.append(
            Record(
                id: id, sourceDocumentID: sourceDocumentID, privacyEpoch: privacyEpoch, exportID: exportID,
                pixelCount: pixels, hasUploadedURL: hasUploadedURL))
    }

    public func record(for id: PinID) -> Record? {
        records.first { $0.id == id }
    }

    public func beginReopen(for id: PinID) -> Ticket? {
        guard let rec = record(for: id) else { return nil }
        return Ticket(
            pinID: id, generation: requestGeneration, privacyEpoch: rec.privacyEpoch, exportID: rec.exportID)
    }

    /// Post-await TOCTOU check: accepts reopen only if generation, pin existence, privacyEpoch, and
    /// exportID all still match.
    public func acceptsReopen(_ ticket: Ticket) -> Bool {
        guard ticket.generation == requestGeneration, let current = record(for: ticket.pinID) else {
            return false
        }
        return current.privacyEpoch == ticket.privacyEpoch && current.exportID == ticket.exportID
    }

    @discardableResult
    public mutating func invalidate(documentID: DocumentID, epoch: UInt64) -> [DocumentID] {
        remove { $0.sourceDocumentID == documentID && $0.privacyEpoch < epoch }
    }

    @discardableResult
    public mutating func close(_ id: PinID) -> [DocumentID] {
        remove { $0.id == id }
    }

    @discardableResult
    public mutating func closeAll() -> [DocumentID] {
        requestGeneration &+= 1
        return remove { _ in true }
    }

    public func holdsUploadedLink(for documentID: DocumentID) -> Bool {
        records.contains { $0.sourceDocumentID == documentID && $0.hasUploadedURL }
    }

    public mutating func setKeepsOnTop(_ keepsOnTop: Bool, for id: PinID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].keepsOnTop = keepsOnTop
        if !keepsOnTop { records[index].isClickThrough = false }
    }

    public mutating func setClickThrough(_ isClickThrough: Bool, for id: PinID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].isClickThrough = isClickThrough && records[index].keepsOnTop
    }

    public mutating func unlockAll() {
        for index in records.indices where records[index].isClickThrough {
            records[index].isClickThrough = false
        }
    }

    private mutating func remove(where shouldRemove: (Record) -> Bool) -> [DocumentID] {
        let removed = records.filter(shouldRemove)
        records.removeAll(where: shouldRemove)
        return removed.compactMap(\.exportID)
    }
}
