import Domain
import Foundation
import Testing

@testable import Features

@Suite("ClosedCaptureSlot follows ClosedCaptureSlot.tla (B-6)")
@MainActor
struct ClosedCaptureSlotConformanceTests {
    @Test("Whatever happens to closed captures is a step of the spec")
    func everyMoveFollowsTheSpec() async throws {
        try await SpecTrace.explore(
            SlotRun(), against: "ClosedCaptureSlot",
            actions: [
                "Open", "Close", "CloseUnkept", "Reopen", "Clear", "Tick", "TimerWakes", "LateTimerWakes",
            ])
    }
}

/// Two captures that open and close in editors. A tick is half of the time a closed one is kept.
@MainActor
private final class SlotRun: SpecSystem {
    enum Move: Hashable {
        case open(Int), close(Int), closeUnkept(Int)
        case reopen, clear, tick, timerWakes, lateTimerWakes
    }

    private let h = EditorHarness()
    private let clock = HandClock()
    private let slot: ClosedCaptureSlot
    private var editors: [Int: EditorModel] = [:]
    private var assets: [Int: AssetID] = [:]
    private var released: Set<AssetID> = []
    private var left = 0

    init() { slot = ClosedCaptureSlot(assets: h.assets, clock: clock) }

    /// Closed captures whose pixels are still in memory.
    private var kept: [Int] {
        assets.filter { editors[$0.key] == nil && !released.contains($0.value) }.keys.sorted()
    }

    var state: [String: AnyHashable] {
        [
            "slot": kept.first ?? 0, "left": left, "timer": clock.hasTimer, "late": clock.hasCanceledTimer,
            "editors": editors.keys.sorted(), "kept": kept,
        ]
    }

    var moves: [Move] {
        [1, 2].flatMap { c -> [Move] in
            if editors[c] != nil { return [.close(c), .closeUnkept(c)] }
            return kept.contains(c) ? [] : [.open(c)]
        } + [.reopen, .clear, .tick, .timerWakes, .lateTimerWakes]
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        let wasKept = kept.first
        let step = try steps(of: move, wasKept: wasKept)
        await drain(8)
        released.formUnion(h.assets.released.dropFirst(released.count))
        if kept.isEmpty { left = 0 }
        try #require(slot.isEmpty == (left == 0), "it can be reopened exactly while it has time left")
        return step.map { [$0] } ?? []
    }

    private func steps(of move: Move, wasKept: Int?) throws -> SpecStep? {
        switch move {
        case .open(let c):
            let session = EditorFixtures.session()
            assets[c] = session.document.assets.keys.first
            editors[c] = EditorModel(session: session, environment: h.model.environment)
            return SpecStep("Open", c)
        case .close(let c):
            slot.close(try #require(editors[c]))
            (editors[c], left) = (nil, 2)
            return SpecStep("Close", c)
        case .closeUnkept(let c):
            let session = try #require(editors[c]).session
            slot.close(EditorModel(session: session, environment: h.model.environment, autoRedacts: true))
            (editors[c], left) = (nil, 0)
            return SpecStep("CloseUnkept", c)
        case .reopen:
            if let session = slot.take() {
                let c = try #require(wasKept)
                try #require(session.document.assets[assets[c] ?? AssetID()] != nil)
                editors[c] = EditorModel(session: session, environment: h.model.environment)
            }
            return wasKept.map { _ in SpecStep("Reopen") }
        case .clear:
            slot.clear()
            return wasKept.map { _ in SpecStep("Clear") }
        case .tick:
            clock.pass(ClosedCaptureSlot.lifetime / 2)
            left = max(0, left - 1)
            return wasKept.map { _ in SpecStep("Tick") }
        case .timerWakes:
            defer { clock.wake() }
            return clock.hasTimer ? SpecStep("TimerWakes") : nil
        case .lateTimerWakes:
            defer { clock.wake(canceled: true) }
            return clock.hasCanceledTimer ? SpecStep("LateTimerWakes") : nil
        }
    }
}
