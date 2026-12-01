import CoreGraphics
import Domain
import Foundation
import Observation
import Testing

@testable import Features

// Failure modes (FR-09, PIN-01): exceeding the pin budget; pinning a document whose revision or
// privacy epoch changed while rendering; a render failure; a later redaction leaving a stale raw
// view on screen; closed pins retaining their pixels; out-of-range opacity/zoom.
@MainActor
final class PinsHarness {
    let renderer = FakeRenderService()
    let settings = SettingsStore(storage: MemoryPreferenceStorage())
    let model: PinsModel

    init() {
        let export = ExportCoordinator(
            exporter: FakeExportService(), clipboard: FakeClipboard(), files: FakeFileSink(), drag: FakeDragSink(),
            printer: FakePrinter(), folders: FakeSaveFolders(), clock: ManualClock(), settings: settings)
        model = PinsModel(renderer: renderer, settings: settings, export: export)
    }
}

@Suite("PinsModel (FR-09, PIN-01)")
@MainActor
struct PinsModelTests {

    @Test("Pins share a pixel budget; a pin that would exceed it is refused and nothing is added")
    func pinPixelBudget() throws {
        let h = PinsHarness()
        let side = Int(Double(PinLimits.maxTotalPixels / 2).squareRoot())
        let big = try #require(makeImage(width: side, height: side))
        try h.model.add(big, source: nil, displayScale: 1)
        #expect(throws: PinError.memoryBudgetExceeded) {
            try h.model.add(big, source: nil, displayScale: 1)
            try h.model.add(big, source: nil, displayScale: 1)
        }
        #expect(h.model.pins.count == 2, "the pin that would cross the budget is not added")
        #expect(h.model.retainedPixelCount <= PinLimits.maxTotalPixels)
        h.model.close(h.model.pins[0].id)
        try h.model.add(big, source: nil, displayScale: 1)
        #expect(h.model.pins.count == 2, "closing a pin releases its share of the budget")
    }

    @Test("A pin records the source document and privacy epoch and uses the default opacity")
    func pinRecordsIdentity() async throws {
        let h = PinsHarness()
        h.settings.update { $0.pinDefaultOpacity = 0.6 }
        let session = TestFixtures.session()
        let id = try await h.model.pin(session, currentSession: { session })
        let pin = try #require(h.model.pins.first { $0.id == id })
        #expect(pin.sourceDocumentID == session.document.id)
        #expect(pin.privacyEpoch == session.privacyEpoch)
        #expect(pin.opacity == 0.6)
        #expect(pin.zoom == 1)
    }

    @Test("A render whose document changed meanwhile is discarded")
    func staleRenderDiscarded() async throws {
        let h = PinsHarness()
        let pending = Pending<Result<CGImage, ExportServiceError>>()
        h.renderer.pending = pending
        let box = SessionBox(TestFixtures.session())
        let original = box.session

        let task = Task { try await h.model.pin(original, currentSession: { box.session }) }
        await waitFor("rendering") { pending.waiterCount == 1 }
        try box.session.addSecureMask(covering: Rect(x: 0, y: 0, width: 2, height: 2))
        let image = try #require(makeImage())
        pending.resolve(.success(image))
        await #expect(throws: PinError.staleDocument) { try await task.value }
        #expect(h.model.pins.isEmpty)
    }

    @Test("A privacy-epoch change removes stale pins of that document only")
    func epochInvalidation() async throws {
        let h = PinsHarness()
        var session = TestFixtures.session()
        let other = TestFixtures.session()
        _ = try await h.model.pin(session, currentSession: { session })
        _ = try await h.model.pin(other, currentSession: { other })

        try session.addSecureMask(covering: Rect(x: 0, y: 0, width: 2, height: 2))
        h.model.invalidate(documentID: session.document.id, epoch: session.privacyEpoch)
        #expect(h.model.pins.count == 1)
        #expect(h.model.pins.first?.sourceDocumentID == other.document.id)

        // The current epoch does not invalidate pins made at that epoch.
        let current = try await h.model.pin(session, currentSession: { session })
        h.model.invalidate(documentID: session.document.id, epoch: session.privacyEpoch)
        #expect(h.model.pins.contains { $0.id == current })
    }

    @Test("Closing a pin releases its image")
    func closeReleasesImage() async throws {
        let h = PinsHarness()
        weak var weakImage: CGImage?
        let id: PinID = try autoreleasepool {
            guard let image = makeImage(width: 64, height: 64) else { throw TestError() }
            weakImage = image
            return try h.model.add(image, source: nil, displayScale: 1)
        }
        #expect(weakImage != nil)
        h.model.close(id)
        #expect(h.model.pins.isEmpty)
        #expect(weakImage == nil)
    }

    @Test(
        "Overlapping pin requests are bounded by the free slots before they reach the renderer",
        .timeLimit(.minutes(1)))
    func overlappingPinRequestsAreBounded() async throws {
        let h = PinsHarness()
        let session = TestFixtures.session()
        for _ in 0..<2 { _ = try await h.model.pin(session, currentSession: { session }) }
        let baseline = h.renderer.renderCount
        let pending = Pending<Result<CGImage, ExportServiceError>>()
        h.renderer.pending = pending

        let free = PinLimits.maxPins - h.model.pins.count
        let tasks = (0..<(free + 3)).map { _ in Task { try await h.model.pin(session, currentSession: { session }) } }
        await waitFor("admitted renders") { pending.waiterCount == free }
        await drain()
        #expect(h.renderer.renderCount - baseline == free, "excess requests never reach the renderer")
        #expect(h.model.canAddPin == false, "reserved slots count as taken")

        var limited = 0
        let image = try #require(makeImage())
        // Release every held render (a defective model would hold more than `free`).
        while pending.resolve(.success(image)) {}
        for task in tasks {
            do { _ = try await task.value } catch { if (error as? PinError) == .limitReached { limited += 1 } }
        }
        #expect(limited == 3)
        #expect(h.model.pins.count == PinLimits.maxPins)
    }

    @Test("A reservation is released when its render fails, is rejected, or is canceled", .timeLimit(.minutes(1)))
    func reservationReleased() async throws {
        let h = PinsHarness()
        let session = TestFixtures.session()

        h.renderer.shouldFail = true
        for _ in 0..<(PinLimits.maxPins + 2) {
            await #expect(throws: PinError.renderFailed) {
                _ = try await h.model.pin(session, currentSession: { session })
            }
        }
        #expect(h.model.canAddPin, "failed renders give their slot back")
        h.renderer.shouldFail = false

        for _ in 0..<(PinLimits.maxPins + 2) {
            await #expect(throws: PinError.staleDocument) {
                _ = try await h.model.pin(session, currentSession: { nil })
            }
        }
        #expect(h.model.canAddPin, "rejected completions give their slot back")

        let pending = Pending<Result<CGImage, ExportServiceError>>()
        h.renderer.pending = pending
        let tasks = (0..<PinLimits.maxPins).map { _ in
            Task { try await h.model.pin(session, currentSession: { nil }) }
        }
        await waitFor("renders held") { pending.waiterCount == PinLimits.maxPins }
        for task in tasks { task.cancel() }
        for _ in tasks { pending.resolve(.failure(ExportServiceError(.renderFailed))) }
        for task in tasks { _ = await task.result }
        #expect(h.model.canAddPin, "canceled requests give their slot back")
        #expect(h.model.pins.isEmpty)
    }

    @Test("Close all discards a pin request that was still rendering", .timeLimit(.minutes(1)))
    func closeAllInvalidatesPendingPin() async throws {
        let h = PinsHarness()
        let session = TestFixtures.session()
        _ = try await h.model.pin(session, currentSession: { session })
        let pending = Pending<Result<CGImage, ExportServiceError>>()
        h.renderer.pending = pending
        let task = Task { try await h.model.pin(session, currentSession: { session }) }
        await waitFor("rendering") { pending.waiterCount == 1 }

        h.model.closeAll()
        pending.resolve(.success(try #require(makeImage())))
        await #expect(throws: PinError.staleDocument) { _ = try await task.value }
        #expect(h.model.pins.isEmpty, "the older request must not reopen a pin")
        #expect(h.model.canAddPin, "its reservation is released")

        h.renderer.pending = nil
        _ = try await h.model.pin(session, currentSession: { session })
        #expect(h.model.pins.count == 1, "requests made after Close All still work")
    }

    @Test("Opacity and zoom are clamped to their ranges")
    func clamping() async throws {
        let h = PinsHarness()
        let session = TestFixtures.session()
        let id = try await h.model.pin(session, currentSession: { session })
        h.model.setOpacity(0, for: id)
        h.model.setZoom(100, for: id)
        let pin = try #require(h.model.pins.first)
        #expect(pin.opacity == PinsModel.opacityRange.lowerBound)
        #expect(pin.zoom == PinsModel.zoomRange.upperBound)
        h.model.setOpacity(.nan, for: id)
        #expect(h.model.pins.first?.opacity == PinsModel.opacityRange.lowerBound)
    }

    @Test("Toggling click-through notifies Observation trackers on hasClickThroughPin")
    func hasClickThroughPinNotifiesObservation() async throws {
        let h = PinsHarness()
        let session = TestFixtures.session()
        let id = try await h.model.pin(session, currentSession: { session })
        h.model.setKeepsOnTop(true, for: id)

        nonisolated(unsafe) var invalidated = false
        let initial = withObservationTracking {
            h.model.hasClickThroughPin
        } onChange: {
            invalidated = true
        }
        #expect(initial == false)
        h.model.setClickThrough(true, for: id)
        #expect(h.model.hasClickThroughPin == true)
        #expect(invalidated == true, "hasClickThroughPin must be backed by observed state")
    }
}
