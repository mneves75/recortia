import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Testing

@testable import Features

@Suite("CaptureCoordinator freezes the screen as CaptureFreeze.tla says (FR-02, SEC-11)")
@MainActor
struct CaptureFreezeConformanceTests {
    @Test("Whatever happens during a region selection is a step of the spec")
    func everyMoveFollowsTheSpec() async throws {
        try await SpecTrace.explore(
            FreezeRun(), against: "CaptureFreeze",
            actions: [
                "Select", "Toggle", "ReadFails", "ReadSucceeds", "LateRead", "Expire", "Capture", "End", "Moved",
                "Allow", "Tick",
            ])
    }
}

/// Region selections on one display that can change its configuration. A tick is as long as a still lasts.
@MainActor
private final class FreezeRun: SpecSystem {
    enum Move: Hashable {
        case select, toggle, readFails, readIsRefused, readSucceeds, lateRead, expiryWakes, permissionCheck
        case capture, captureOutlivesRead, end, moved, allow, tick
    }

    private static let displays = [1, 2].map {
        DisplayInfo(id: 1, frame: Rect(x: 0, y: 0, width: 8, height: 8), pointPixelScale: 1, fingerprint: "\($0)")
    }

    private let service = FakeCaptureService()
    private let permission = FakeScreenPermission()
    private let reads = Pending<Result<(CGImage, CaptureGeometry), CaptureError>>()
    private let clock = HandClock()
    private let coordinator: CaptureCoordinator

    private var display = 1
    private var shown = 1
    private var request = 0
    private var frozenAt = 0
    private var now = 0
    private var captured = 0

    init() {
        service.displayList = [Self.displays[0]]
        service.pendingCapture = reads
        coordinator = CaptureCoordinator(
            capture: service, permission: permission, assets: FakeAssetService(), clock: clock,
            settings: SettingsStore(storage: MemoryPreferenceStorage()), sound: nil, elements: nil)
        coordinator.onCaptured = { [weak self] _ in self?.captured += 1 }
    }

    private var still: [String: AnyHashable] {
        guard let freeze = coordinator.regionFreeze else {
            return ["phase": "live", "request": 0, "display": 0, "deadline": 0]
        }
        var phase = "frozen"
        if case .preparing = freeze { phase = "preparing" }
        return [
            "phase": phase, "request": request, "display": Int(freeze.display.fingerprint) ?? 0,
            "deadline": frozenAt + 1,
        ]
    }

    private var isPreparing: Bool { still["phase"] == AnyHashable("preparing") }

    var state: [String: AnyHashable] {
        [
            "selecting": coordinator.state == .selecting, "request": request, "shown": shown, "still": still,
            "reads": reads.waiterCount == 0 ? [] : [isPreparing ? "wanted" : "late"],
            "display": display, "allowed": permission.isGranted, "now": now,
        ]
    }

    var place: AnyHashable {
        [
            coordinator.state == .selecting, still["phase"], reads.waiterCount, shown == display,
            still["display"] == AnyHashable(display), permission.isGranted,
            coordinator.regionFreeze != nil && now > frozenAt,
        ] as [AnyHashable?]
    }

    var moves: [Move] {
        var moves: [Move] = [
            .select, .toggle, .expiryWakes, .permissionCheck, .capture, .end, .moved, .allow, .tick,
        ]
        if reads.waiterCount > 0 {
            moves += isPreparing ? [.readFails, .readIsRefused, .readSucceeds] : [.lateRead, .captureOutlivesRead]
        }
        return moves
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        let steps = try await steps(of: move)
        // A timer that was stopped can still wake up, and must do nothing.
        await drain(8)
        clock.wake(canceled: true)
        await drain(8)
        return steps
    }

    private func steps(of move: Move) async throws -> [SpecStep] {
        let wasSelecting = coordinator.state == .selecting
        let wasFrozen = coordinator.regionFreeze != nil
        switch move {
        case .select:
            coordinator.start(.region)
            guard permission.isGranted else { return wasSelecting ? [SpecStep("End")] : [] }
            (request, shown) = (request + 1, display)
            return [SpecStep("Select")]
        case .toggle:
            if coordinator.regionFreeze == nil { frozenAt = now }
            coordinator.toggleRegionFreeze(on: Self.displays[shown - 1])
            return wasSelecting ? [SpecStep("Toggle")] : []
        case .readFails:
            reads.resolve(.failure(.targetUnavailable))
            return [SpecStep("ReadFails")]
        case .readIsRefused:
            // A still that is due and may not be shown any more already ends the selection by itself.
            let hasEnded = now > frozenAt && !(permission.isGranted && shown == display)
            reads.resolve(.failure(.permissionDenied))
            return hasEnded ? [SpecStep("ReadFails")] : [SpecStep("ReadFails"), SpecStep("End")]
        case .readSucceeds:
            try answerRead()
            return [SpecStep("ReadSucceeds")]
        case .lateRead:
            try answerRead()
            return [SpecStep("LateRead")]
        case .expiryWakes:
            let isDue = wasFrozen && now > frozenAt
            clock.wake { $0 >= .seconds(1) }
            return isDue ? [SpecStep("Expire")] : []
        case .permissionCheck:
            clock.wake { $0 < .seconds(1) }
            return wasFrozen && !permission.isGranted ? [SpecStep("End")] : []
        case .capture, .captureOutlivesRead:
            return try await capture(waitsForRead: move == .capture)
        case .end:
            coordinator.cancel()
            return wasSelecting ? [SpecStep("End")] : []
        case .moved:
            display = 3 - display
            service.displayList = [Self.displays[display - 1]]
            return [SpecStep("Moved", display)]
        case .allow:
            permission.isGranted.toggle()
            return [SpecStep("Allow", permission.isGranted)]
        case .tick:
            clock.pass(.seconds(60))
            now += 1
            return [SpecStep("Tick")]
        }
    }

    private func answerRead() throws {
        let display = Self.displays[shown - 1]
        let image = try #require(makeImage())
        let geometry = CaptureGeometry(
            source: .display(id: display.id), desktopBounds: display.frame, pointPixelScale: 1,
            pixelSize: PixelSize(width: 8, height: 8), capturedAt: Date(timeIntervalSince1970: 0))
        reads.resolve(.success((image, geometry)))
    }

    /// A capture first waits for a display read that nobody wants any more, up to a limit.
    private func capture(waitsForRead: Bool) async throws -> [SpecStep] {
        guard coordinator.state == .selecting else { return [] }
        let isLive = coordinator.regionFreeze == nil
        let hasLateRead = isLive && reads.waiterCount > 0
        let before = captured
        let isCommitted = coordinator.commitRegion(
            Rect(x: 1, y: 1, width: 4, height: 4), on: Self.displays[shown - 1])
        await drain(8)
        var steps = [SpecStep("Capture")]
        guard isCommitted else { return steps }
        if hasLateRead, !waitsForRead {
            clock.pass(CaptureCoordinator.freezeDrainTimeout)
            clock.wake { $0 == CaptureCoordinator.freezeDrainTimeout }
        } else {
            if hasLateRead {
                try answerRead()
                await drain(8)
                steps.append(SpecStep("LateRead"))
            }
            if isLive {
                try #require(reads.waiterCount == 1, "the capture itself")
                try answerRead()
            }
        }
        // The crop of a still is made off the main actor.
        for _ in 0..<2000 where coordinator.state == .capturing { try await Task.sleep(for: .milliseconds(1)) }
        // Without screen access nothing is captured, even when the pixels were already read.
        let isRefused = !permission.isGranted || (hasLateRead && !waitsForRead)
        try #require(captured == before + (isRefused ? 0 : 1))
        return steps
    }
}
