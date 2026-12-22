import Foundation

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
