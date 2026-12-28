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
/// released on close, never restored after quit. `specs/tla/PinSlotLifecycle.tla` describes every step.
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
    @ObservationIgnored private var rendering = 0
    /// How often the pins still rendering were dropped.
    @ObservationIgnored private var cancellations = 0

    public init(renderer: any RenderService, settings: SettingsStore, export: ExportCoordinator) {
        self.renderer = renderer
        self.settings = settings
        self.exports = export
    }

    /// True while a new pin has a free slot, counting renders already admitted.
    var canAddPin: Bool { pins.count + rendering < PinLimits.maxPins }

    var retainedPixelCount: Int { pins.reduce(0) { $0 + $1.image.width * $1.image.height } }

    /// Renders `session` through the sanitizing renderer and pins the result, unless the live
    /// session moved on while rendering.
    @discardableResult
    public func pin(
        _ session: DocumentSession, takesFocus: Bool = true, uploadedURL: URL? = nil,
        currentSession: () -> DocumentSession?
    ) async throws(PinError) -> PinID {
        guard canAddPin else { throw .limitReached }
        // The slot stays reserved until the renderer returns, even if the caller is canceled or
        // Close All runs meanwhile: the image is still allocated until then.
        rendering += 1
        defer { rendering -= 1 }
        let cancellations = cancellations
        let identity = session.requestIdentity()
        let image: CGImage
        do {
            image = try await renderer.render(session.document, scale: 1)
        } catch {
            throw .renderFailed
        }
        guard cancellations == self.cancellations, let current = currentSession(), current.accepts(identity)
        else { throw .staleDocument }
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
    /// any pre-redaction source asset and returns nil if the pin was closed or invalidated while suspended.
    public func reopenSession(
        for id: PinID, assets: any ImageAssetService
    ) async throws(ImportFailure) -> DocumentSession? {
        guard let pin = pin(for: id) else { return nil }
        let info: ImageAssetInfo
        do throws(ImportError) {
            info = try await assets.registerSanitized(pin.image)
        } catch {
            guard self.pin(for: id) != nil else { return nil }
            throw ImportFailure(error)
        }
        guard !Task.isCancelled, self.pin(for: id) != nil else {
            assets.release(info.id)
            return nil
        }
        let document = Document(asset: info)
        if let source = pin.sourceDocumentID { exports.shareLibraryCopy(of: source, with: document.id) }
        return DocumentSession(document: document)
    }

    private func insert(
        _ image: CGImage, source: RequestIdentity?, displayScale: Double, exportable: Bool, takesFocus: Bool,
        uploadedURL: URL?
    ) throws(PinError) -> PinID {
        guard retainedPixelCount + image.width * image.height <= PinLimits.maxTotalPixels else {
            throw .memoryBudgetExceeded
        }
        let pin = Pin(
            id: PinID(), image: image, sourceDocumentID: source?.documentID,
            privacyEpoch: source?.privacyEpoch ?? 0,
            exportID: exportable ? DocumentID() : nil,
            displayScale: displayScale.isFinite && displayScale > 0 ? displayScale : 1,
            takesFocus: takesFocus,
            uploadedURL: uploadedURL.flatMap { ExternalLinkPolicy.canOpen($0) ? $0 : nil },
            opacity: settings.preferences.pinDefaultOpacity, zoom: 1)
        pins.append(pin)
        return pin.id
    }

    /// Drops every pin of `documentID` rendered before privacy epoch `epoch` (RED-03).
    public func invalidate(documentID: DocumentID, epoch: UInt64) {
        remove { $0.sourceDocumentID == documentID && $0.privacyEpoch < epoch }
    }

    public func close(_ id: PinID) {
        remove { $0.id == id }
    }

    public func closeAll() {
        cancelRendering()
        remove { _ in true }
    }

    /// A pin that is still rendering never appears; the pins on screen stay.
    public func cancelRendering() {
        cancellations += 1
    }

    /// Whether an open pin currently holds a validated uploaded link for `documentID` (G-10).
    public func holdsUploadedLink(for documentID: DocumentID) -> Bool {
        pins.contains { $0.sourceDocumentID == documentID && $0.uploadedURL != nil }
    }

    /// Copies or drags out the pin's sanitized raster through the export pipeline (PIN-02). A pin
    /// without an export identity, or one removed before the export commits, exports nothing.
    public func export(_ action: PinExportAction, _ id: PinID) async -> ExportOutcome {
        guard let pin = pin(for: id), let exportID = pin.exportID else { return .failed(.staleDocument) }
        return await exports.export(
            action, pinned: pin.image, exportID: exportID, privacyEpoch: pin.privacyEpoch,
            isCurrent: { [weak self] in self?.pins.contains { $0.exportID == exportID } == true })
    }

    /// Removes pins and revokes any drag offer made from them.
    private func remove(where isGone: (Pin) -> Bool) {
        let gone = pins.filter(isGone)
        guard !gone.isEmpty else { return }
        pins.removeAll(where: isGone)
        for exportID in gone.compactMap(\.exportID) { exports.invalidatePendingDrag(documentID: exportID) }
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
        update(id) {
            $0.keepsOnTop = keepsOnTop
            if !keepsOnTop { $0.isClickThrough = false }
        }
    }

    /// Refused for a pin that is not on top.
    public func setClickThrough(_ isClickThrough: Bool, for id: PinID) {
        update(id) { $0.isClickThrough = isClickThrough && $0.keepsOnTop }
    }

    /// True while a pin ignores the mouse: Unlock All Pins is enabled exactly then.
    /// Reads the observable `pins` array so SwiftUI menu bindings invalidate when toggled.
    public var hasClickThroughPin: Bool { pins.contains(where: \.isClickThrough) }

    /// Unlock All Pins: every pin takes clicks again and keeps its level.
    public func unlockAll() {
        for index in pins.indices where pins[index].isClickThrough { pins[index].isClickThrough = false }
    }

    public func pin(for id: PinID) -> Pin? {
        pins.first { $0.id == id }
    }

    private func update(_ id: PinID, _ change: (inout Pin) -> Void) {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return }
        change(&pins[index])
    }
}
