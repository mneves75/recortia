import CoreGraphics
import Domain
import Foundation
import Imaging
import Testing

@testable import Features

@Suite("PinsModel follows PinSlotLifecycle.tla (PIN-01, RED-03)")
@MainActor
struct PinSlotConformanceTests {
    @Test("Whatever happens to pins is a step of the spec")
    func everyMoveFollowsTheSpec() async throws {
        try await SpecTrace.explore(
            try PinRun(), against: "PinSlotLifecycle",
            actions: [
                "Render", "Rendered", "Add", "ChangeMasks", "Close", "CloseAll", "KeepOnTop", "ClickThrough",
                "Unlock", "Reopen", "Registered",
            ])
    }
}

/// The spec has two places and three units of pixels. Small pins that belong to no document take the
/// other places, and a unit is a third of the real budget.
@MainActor
private final class PinRun: SpecSystem {
    enum Move: Hashable {
        case render(Int), rendered(Int, Bool), add(Int)
        case close(Int), keepOnTop(Int, Bool), clickThrough(Int, Bool), reopen(Int)
        case changeMasks, closeAll, unlock, registered
    }

    /// What only the test knows about a pin, from its request on.
    private struct Request {
        let id: Int
        let masks: Int
        let closings: Int
        let pixels: Int
    }

    private let renderer = FakeRenderService()
    private let renderings = Pending<Result<CGImage, ExportServiceError>>()
    private let assets = HeldRegistration()
    private let model: PinsModel
    private let images: [Int: CGImage]
    private let tiny: CGImage

    private var session = EditorFixtures.session()
    private var closings = 0
    private var created = 0
    private var requests: [PinID: Request] = [:]
    private var renders: [Request] = []
    private var reopening: Int?
    private var opened = 0

    init() throws {
        let h = EditorHarness()
        renderer.pending = renderings
        model = PinsModel(renderer: renderer, settings: h.settings, export: h.export)
        images = try [1: Self.blank(width: 4000), 2: Self.blank(width: 8000)]
        tiny = try #require(makeImage(width: 1, height: 1))
        try fillOtherPlaces()
    }

    /// One bit per pixel: only its size counts here.
    private static func blank(width: Int) throws -> CGImage {
        let height = 3999
        let provider = try #require(CGDataProvider(data: Data(count: width / 8 * height) as CFData))
        return try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: width / 8,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
    }

    private func fillOtherPlaces() throws {
        for _ in 0..<PinLimits.maxPins - 2 { try model.add(tiny, source: nil, displayScale: 1) }
    }

    private var pins: [(pin: Pin, request: Request)] {
        model.pins.compactMap { pin in requests[pin.id].map { (pin, $0) } }
    }

    private static func record(_ request: Request, masks: Int, onTop: Bool, through: Bool) -> [String: AnyHashable] {
        [
            "id": request.id, "masks": masks, "closings": request.closings, "pixels": request.pixels,
            "onTop": onTop, "through": through,
        ]
    }

    var state: [String: AnyHashable] {
        [
            "masks": Int(session.privacyEpoch), "closings": closings, "created": created, "opened": opened,
            "pins": pins.map {
                Self.record(
                    $0.request, masks: Int($0.pin.privacyEpoch), onTop: $0.pin.keepsOnTop,
                    through: $0.pin.isClickThrough)
            },
            "renders": renders.map { Self.record($0, masks: $0.masks, onTop: false, through: false) },
            "reopening": reopening.map { [$0] } ?? [],
        ]
    }

    var place: AnyHashable {
        [
            pins.map { [$0.request.pixels, $0.pin.keepsOnTop, $0.pin.isClickThrough] as [AnyHashable] },
            renders.map { render -> [AnyHashable] in
                [render.pixels, render.masks == Int(session.privacyEpoch), render.closings == closings]
            },
            reopening.map { id in pins.firstIndex { $0.request.id == id } ?? -1 },
        ] as [AnyHashable]
    }

    var moves: [Move] {
        var moves: [Move] = [.changeMasks, .closeAll, .unlock, .render(1), .render(2), .add(1), .add(2)]
        moves += renders.indices.flatMap { [.rendered($0, true), .rendered($0, false)] }
        for index in pins.indices {
            moves += [.close(index), .keepOnTop(index, true), .keepOnTop(index, false)]
            moves += [.clickThrough(index, true), .clickThrough(index, false)]
            if reopening == nil { moves.append(.reopen(index)) }
        }
        return reopening == nil ? moves : moves + [.registered]
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        switch move {
        case .render(let pixels):
            let request = nextRequest(pixels)
            let requested = session
            Task { [self] in
                let id = try? await model.pin(requested, currentSession: { self.session })
                if let id { requests[id] = request }
            }
            await drain(8)
            guard renderings.waiterCount > renders.count else { return [] }
            renders.append(request)
            created += 1
            return [SpecStep("Render", pixels)]
        case .rendered(let index, let ok):
            let request = renders.remove(at: index)
            let image = try #require(images[request.pixels])
            renderings.resolve(ok ? .success(image) : .failure(ExportServiceError(.renderFailed)), at: index)
            await drain(8)
            return [SpecStep("Rendered", Self.record(request, masks: request.masks, onTop: false, through: false), ok)]
        case .add(let pixels):
            let image = try #require(images[pixels])
            guard let id = try? model.add(image, source: session.requestIdentity(), displayScale: 1) else { return [] }
            requests[id] = nextRequest(pixels)
            created += 1
            return [SpecStep("Add", pixels)]
        case .changeMasks:
            if session.canUndo { session.undo() } else {
                _ = try session.addSecureMask(covering: Rect(x: 0, y: 0, width: 9, height: 9))
            }
            model.invalidate(documentID: session.document.id, epoch: session.privacyEpoch)
            return [SpecStep("ChangeMasks")]
        case .closeAll:
            model.closeAll()
            closings += 1
            try fillOtherPlaces()
            return [SpecStep("CloseAll")]
        case .unlock:
            model.unlockAll()
            return [SpecStep("Unlock")]
        case .close(let index):
            return [SpecStep("Close", change(index) { model.close($0) })]
        case .keepOnTop(let index, let on):
            return [SpecStep("KeepOnTop", change(index) { model.setKeepsOnTop(on, for: $0) }, on)]
        case .clickThrough(let index, let on):
            return [SpecStep("ClickThrough", change(index) { model.setClickThrough(on, for: $0) }, on)]
        case .reopen(let index):
            let (pin, request) = pins[index]
            Task { [self] in
                opened = await model.reopenSession(for: pin.id, assets: assets) == nil ? 0 : request.id
                reopening = nil
            }
            await drain(8)
            reopening = request.id
            return [SpecStep("Reopen", request.id)]
        case .registered:
            let id = try #require(reopening)
            let released = assets.releaseCount
            assets.registrations.resolve(())
            await drain(8)
            try #require((assets.releaseCount > released) == (opened == 0), "an image nobody opens is released")
            return [SpecStep("Registered", id)]
        }
    }

    private func nextRequest(_ pixels: Int) -> Request {
        Request(id: created + 1, masks: Int(session.privacyEpoch), closings: closings, pixels: pixels)
    }

    /// Makes the change and returns the pin as the spec had it before.
    private func change(_ index: Int, _ change: (PinID) -> Void) -> [String: AnyHashable] {
        let (pin, request) = pins[index]
        change(pin.id)
        return Self.record(
            request, masks: Int(pin.privacyEpoch), onTop: pin.keepsOnTop, through: pin.isClickThrough)
    }
}

/// Registers a pin's image only when told.
@MainActor
private final class HeldRegistration: ImageAssetService {
    let registrations = Pending<Void>()
    private(set) var releaseCount = 0

    func registerSanitized(_ image: CGImage) async throws(ImportError) -> ImageAssetInfo {
        await registrations.wait()
        return ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 8, height: 8), origin: .imported)
    }
    func release(_ id: AssetID) { releaseCount += 1 }

    func importImage(_ data: Data, origin: AssetOrigin) async throws(ImportError) -> ImageAssetInfo {
        throw .unreadable
    }
    func registerCapture(_ image: CGImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo {
        throw .unreadable
    }
    func registerStitched(_ image: CGImage, partialReason: ScrollPartialReason?, pointPixelScale: Double)
        async throws(ImportError) -> ImageAssetInfo
    {
        throw .unreadable
    }
}
