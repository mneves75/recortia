import CoreGraphics
import Domain
import Foundation
import Imaging
import Observation

public typealias PinID = TypedID<PinTag>
public enum PinTag {}

public enum PinError: Error, Hashable, Sendable {
    case limitReached
    /// Adding the pin would exceed `PinLimits.maxTotalPixels`.
    case memoryBudgetExceeded
    case renderFailed
    /// The document changed (revision or privacy epoch) while its pin was rendering.
    case staleDocument
}

public enum PinExportAction: Hashable, Sendable {
    case copy
    case drag
}

/// A reference: only a rendered, sanitized image plus the identity it was rendered from.
/// It never references source assets, so it cannot show pixels a later redaction removed.
public struct Pin: Identifiable, Sendable {
    public let id: PinID
    public let image: CGImage
    let sourceDocumentID: DocumentID?
    public let privacyEpoch: UInt64
    /// Names this pin's exports. Only a pin rendered from a document through the sanitizing
    /// renderer has one; an image added directly cannot be copied or dragged out.
    public let exportID: DocumentID?
    /// Pixels per point used to show the image at its captured size; 1 for imported images.
    public let displayScale: Double
    /// Whether the pin takes keyboard focus when it first appears.
    public let takesFocus: Bool
    /// Validated GitHub upload link from the capture that created this pin, when uploaded (G-10).
    /// Checked against `ExternalLinkPolicy.canOpen` at admission; never steals focus.
    public let uploadedURL: URL?
    public var opacity: Double
    public var zoom: Double
    /// Floats above normal windows (ADR-007 amendment). Off for every new pin, so by default a pin
    /// stays a normal-level window that window switchers list.
    public var keepsOnTop = false
    /// Lets clicks reach the window below. Only a pin on top can be click-through; Unlock All Pins
    /// in the menus ends it, because a click-through pin cannot be clicked to turn it off.
    public var isClickThrough = false
}

/// Reference pins (FR-09, PIN-01): at most `PinLimits.maxPins`, invalidated on privacy changes,
/// released on close, never restored after quit.
@MainActor
@Observable
public final class PinsModel {
    public static let opacityRange: ClosedRange<Double> = SettingsStore.opacityRange
    static let zoomRange: ClosedRange<Double> = 0.25...4

    public private(set) var pins: [Pin] = []
    /// Increments on Bring Pins Forward; pin windows observe it and order themselves front.
    public private(set) var bringForwardRequest = 0

    @ObservationIgnored private let renderer: any RenderService
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let exports: ExportCoordinator
    @ObservationIgnored private var slotMachine = PinSlotStateMachine<PinID, DocumentID>()

    public init(renderer: any RenderService, settings: SettingsStore, export: ExportCoordinator) {
        self.renderer = renderer
        self.settings = settings
        self.exports = export
    }

    /// True while a new pin has a free slot, counting renders already admitted.
    var canAddPin: Bool { slotMachine.canAddPin }

    var retainedPixelCount: Int { slotMachine.retainedPixelCount }

    /// Renders `session` through the sanitizing renderer and pins the result, unless the live
    /// session moved on while rendering.
    @discardableResult
    public func pin(
        _ session: DocumentSession, takesFocus: Bool = true, uploadedURL: URL? = nil,
        currentSession: () -> DocumentSession?
    ) async throws(PinError) -> PinID {
        // The slot stays reserved until the renderer returns, even if the caller is canceled or
        // Close All runs meanwhile: the image is still allocated until then.
        guard let generation = slotMachine.beginRenderReservation() else { throw .limitReached }
        defer { slotMachine.endRenderReservation() }
        let identity = session.requestIdentity()
        let image: CGImage
        do {
            image = try await renderer.render(session.document, scale: 1)
        } catch {
            throw .renderFailed
        }
        guard slotMachine.isRenderGenerationCurrent(generation) else { throw .staleDocument }
        guard let current = currentSession(), current.accepts(identity) else { throw .staleDocument }
        let scale = session.document.assets.count == 1 ? session.document.assets.values.first?.pointPixelScale : nil
        return try insert(
            image, source: identity, displayScale: scale ?? 1, exportable: true, takesFocus: takesFocus,
            uploadedURL: uploadedURL)
    }

    /// Adds an already rendered, sanitized image.
    @discardableResult
    public func add(
        _ image: CGImage, source: RequestIdentity?, displayScale: Double, uploadedURL: URL? = nil
    ) throws(PinError) -> PinID {
        guard canAddPin else { throw .limitReached }
        return try insert(
            image, source: source, displayScale: displayScale, exportable: false, takesFocus: true,
            uploadedURL: uploadedURL)
    }

    /// Reopens a pin's already sanitized pixels in a fresh editor document (G-10). Never exposes
    /// any pre-redaction source asset and refuses if the pin was closed or invalidated while suspended.
    public func reopenSession(for id: PinID, assets: any ImageAssetService) async -> DocumentSession? {
        guard let pin = pin(for: id), let ticket = slotMachine.beginReopen(for: id) else { return nil }
        guard let info = try? await assets.registerSanitized(pin.image) else { return nil }
        guard !Task.isCancelled, slotMachine.acceptsReopen(ticket), self.pin(for: id) != nil else {
            assets.release(info.id)
            return nil
        }
        let document = Document(asset: info)
        if let source = pin.sourceDocumentID { exports.shareLibraryCopy(of: source, with: document.id) }
        return DocumentSession(document: document)
    }

    /// Appends a pin into a free slot. A rendering request calls this while still holding its own
    /// reservation, so it checks the committed pins only.
    private func insert(
        _ image: CGImage, source: RequestIdentity?, displayScale: Double, exportable: Bool, takesFocus: Bool,
        uploadedURL: URL?
    ) throws(PinError) -> PinID {
        let pinID = PinID()
        let exportID = exportable ? DocumentID() : nil
        let privacyEpoch = source?.privacyEpoch ?? 0
        let validatedURL = uploadedURL.flatMap { ExternalLinkPolicy.canOpen($0) ? $0 : nil }
        do {
            try slotMachine.insert(
                id: pinID, sourceDocumentID: source?.documentID, privacyEpoch: privacyEpoch, exportID: exportID,
                pixelWidth: image.width, pixelHeight: image.height, hasUploadedURL: validatedURL != nil)
        } catch {
            switch error {
            case .limitReached: throw .limitReached
            case .memoryBudgetExceeded: throw .memoryBudgetExceeded
            }
        }
        let pin = Pin(
            id: pinID, image: image, sourceDocumentID: source?.documentID, privacyEpoch: privacyEpoch,
            exportID: exportID,
            displayScale: displayScale.isFinite && displayScale > 0 ? displayScale : 1,
            takesFocus: takesFocus,
            uploadedURL: validatedURL,
            opacity: settings.preferences.pinDefaultOpacity, zoom: 1)
        pins.append(pin)
        return pin.id
    }

    /// Drops every pin of `documentID` rendered before privacy epoch `epoch` (RED-03).
    public func invalidate(documentID: DocumentID, epoch: UInt64) {
        let removedExportIDs = slotMachine.invalidate(documentID: documentID, epoch: epoch)
        syncRemovedPins(exportIDs: removedExportIDs)
    }

    public func close(_ id: PinID) {
        let removedExportIDs = slotMachine.close(id)
        syncRemovedPins(exportIDs: removedExportIDs)
    }

    public func closeAll() {
        let removedExportIDs = slotMachine.closeAll()
        syncRemovedPins(exportIDs: removedExportIDs)
    }

    /// Whether an open pin currently holds a validated uploaded link for `documentID` (G-10).
    public func holdsUploadedLink(for documentID: DocumentID) -> Bool {
        slotMachine.holdsUploadedLink(for: documentID)
    }

    /// Copies or drags out the pin's sanitized raster through the export pipeline (PIN-02). A pin
    /// without an export identity, or one removed before the export commits, exports nothing.
    public func export(_ action: PinExportAction, _ id: PinID) async -> ExportOutcome {
        guard let pin = pin(for: id), let exportID = pin.exportID else { return .failed(.staleDocument) }
        return await exports.export(
            action, pinned: pin.image, exportID: exportID, privacyEpoch: pin.privacyEpoch,
            isCurrent: { [weak self] in self?.pins.contains { $0.exportID == exportID } == true })
    }

    /// Removes pins whose slot records were dropped and revokes any drag offer made from them.
    private func syncRemovedPins(exportIDs: [DocumentID]) {
        pins.removeAll { slotMachine.record(for: $0.id) == nil }
        for exportID in exportIDs {
            exports.invalidatePendingDrag(documentID: exportID)
        }
    }

    public func bringForward() {
        bringForwardRequest += 1
    }

    public func setOpacity(_ opacity: Double, for id: PinID) {
        let value = opacity.isFinite ? opacity : Self.opacityRange.lowerBound
        update(id) { $0.opacity = min(max(value, Self.opacityRange.lowerBound), Self.opacityRange.upperBound) }
    }

    public func setZoom(_ zoom: Double, for id: PinID) {
        let value = zoom.isFinite ? zoom : 1
        update(id) { $0.zoom = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound) }
    }

    /// Turning Keep on Top off also ends click-through: clicks would bring the window below in
    /// front of the pin, which could then not be reached at all.
    public func setKeepsOnTop(_ keepsOnTop: Bool, for id: PinID) {
        slotMachine.setKeepsOnTop(keepsOnTop, for: id)
        syncAppearanceFlags(for: id)
    }

    /// Refused for a pin that is not on top.
    public func setClickThrough(_ isClickThrough: Bool, for id: PinID) {
        slotMachine.setClickThrough(isClickThrough, for: id)
        syncAppearanceFlags(for: id)
    }

    /// True while a pin ignores the mouse: Unlock All Pins is enabled exactly then.
    /// Reads the observable `pins` array so SwiftUI menu bindings invalidate when toggled.
    public var hasClickThroughPin: Bool { pins.contains(where: \.isClickThrough) }

    /// Unlock All Pins: every pin takes clicks again and keeps its level.
    public func unlockAll() {
        slotMachine.unlockAll()
        for index in pins.indices {
            if let rec = slotMachine.record(for: pins[index].id) {
                pins[index].isClickThrough = rec.isClickThrough
            }
        }
    }

    public func pin(for id: PinID) -> Pin? {
        pins.first { $0.id == id }
    }

    private func syncAppearanceFlags(for id: PinID) {
        guard let rec = slotMachine.record(for: id) else { return }
        update(id) {
            $0.keepsOnTop = rec.keepsOnTop
            $0.isClickThrough = rec.isClickThrough
        }
    }

    private func update(_ id: PinID, _ change: (inout Pin) -> Void) {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return }
        change(&pins[index])
    }
}
