import Domain
import Foundation
import Imaging
import RecortiaFixtures
import Testing

@testable import Features

@Suite("ScrollSessionModel follows ScrollSession.tla (FR-10, PERM-02)")
@MainActor
struct ScrollSessionConformanceTests {
    @Test("A long random run is a run of the spec")
    func randomRunFollowsTheSpec() async throws {
        let run = ScrollRun(seed: 0x5C20_000A)
        for _ in 0..<4_000 { try await run.move() }
        #expect(
            Set(run.trace.compactMap(\.action)) == [
                "Command", "Begin", "Denied", "ChooseTarget", "Start", "Pause", "Resume", "Stop", "Interrupt",
                "Leave", "Return", "Frame", "Appended", "SendStep", "StepAnswered", "TimerFired", "EndAnswered",
                "Previewed", "Accept", "Assembled", "Discard",
            ])
        try await SpecTrace.check(run.trace, against: "ScrollSession")
    }
}

/// Answers one fake holds back, oldest first. Late ones no longer count: their session ended, or a
/// newer question replaced them.
@MainActor
private struct Held<Value: Sendable> {
    let pending: Pending<Value>
    private var late = 0

    init(_ pending: Pending<Value>) { self.pending = pending }

    var isAwaited: Bool { pending.waiterCount > late }

    mutating func expire(keeping newest: Int = 0) { late = max(late, pending.waiterCount - newest) }

    /// Gives the oldest answer; false when it came too late.
    mutating func resolve(_ value: Value) -> Bool {
        pending.resolve(value)
        defer { late = max(0, late - 1) }
        return late == 0
    }
}

/// Drives the real model at random and records what happens under its name in the spec.
///
/// The fakes hold every answer back, so a frame, a scroll step or a preview settles before or after
/// any command, even after the session that asked for it. A command the model must refuse and an
/// answer that comes too late have no name: the run checks that they change nothing.
@MainActor
private final class ScrollRun {
    private(set) var trace: [TraceLine] = []

    private let h = ScrollHarness(trusted: true, automaticPreference: true)
    private var model: ScrollSessionModel { h.model }
    private var random: SeededGenerator
    private var away = false
    private var begin: Task<Bool, Never>?

    /// Commands ran since the model last had a turn, so tasks they started may still be queued.
    private var isUnsettled = false
    private var wasAutomatic = false
    private var stepsSent = 0
    private var questionsAsked = 0
    private var streamStopsAtStart = 0

    private var permission: Held<Bool>
    private var appends: Held<Void>
    private var steps: Held<Void>
    private var questions: Held<Void>
    private var previews: Held<Void>
    private var assemblies: Held<Void>

    init(seed: UInt64) {
        random = SeededGenerator(seed: seed)
        let requests = Pending<Bool>()
        h.permission.pendingRequest = requests
        h.frames.holdStarts = true
        h.stitcher.holdAppends = true
        h.stitcher.holdPreview = true
        h.stitcher.holdAssembles = true
        h.stitcher.stationaryFramesForEnd = 2
        h.scroller.holdSteps = true
        h.scroller.holdEndQueries = true
        permission = Held(requests)
        appends = Held(h.stitcher.appends)
        steps = Held(h.scroller.pendingSteps)
        questions = Held(h.scroller.pendingEndQueries)
        previews = Held(h.stitcher.previews)
        assemblies = Held(h.stitcher.assembles)
        trace = [TraceLine(action: nil, params: [], state: settledState)]
    }

    // MARK: The model's state, in the words of the spec

    private var isPaused: Bool {
        if case .paused = model.state { true } else { false }
    }
    private var isCapturing: Bool { model.state == .collecting || isPaused }
    private var isInterruptible: Bool { isCapturing || model.state == .selecting || model.state == .armed }
    /// A Stop or a limit stopped the stream, but waits for the frame that is being matched.
    private var isFinishing: Bool { isCapturing && h.frames.stopCount > streamStopsAtStart }
    private var scrolls: Bool { model.state == .collecting && model.mode == .automatic && !isFinishing }
    /// The other sleeper is the time limit.
    private var isTimerSet: Bool { isCapturing && h.clock.pendingSleepCount == 2 }

    private var phase: String {
        switch model.state {
        case .idle: "idle"
        case .selecting: "selecting"
        case .armed: "armed"
        case .collecting: "collecting"
        case .paused: "paused"
        case .reviewing: "reviewing"
        case .accepted: "accepted"
        case .canceled: "canceled"
        case .failed: "failed"
        }
    }

    private var review: String {
        if model.isPreparingPreview { return "drawing" }
        if model.canAccept { return "ready" }
        return model.canDiscard ? "unusable" : "accepting"
    }

    /// What a command has changed by the time it returns.
    private var state: [String: Any] {
        var session: [String: Any] = ["phase": phase, "...": 0]
        if isCapturing || model.state == .armed { session["automatic"] = model.mode == .automatic }
        if isCapturing || model.state == .reviewing { session["frames"] = min(model.acceptedFrames, 2) }
        if isCapturing { session["finish"] = isFinishing }
        return ["away": away, "s": session]
    }

    /// The same and more, once the model waits for its next answer.
    private var settledState: [String: Any] {
        var all = state
        var session = all["s"] as? [String: Any] ?? [:]
        if isCapturing {
            session["append"] = appends.isAwaited
            session["timer"] = isTimerSet
        }
        if scrolls, !steps.isAwaited { session["step"] = "none" }
        if scrolls, !questions.isAwaited { session["asked"] = "none" }
        if model.state == .reviewing { session["review"] = review }
        all["s"] = session
        all["command"] = permission.isAwaited
        return all
    }

    // MARK: Recording

    private func record(_ action: String, _ params: Any..., state: [String: Any] = [:]) {
        trace.append(TraceLine(action: action, params: params, state: state))
    }

    private func requireUnchanged(_ before: [String: Any], _ now: [String: Any], after event: String) throws {
        let isSame = before as NSDictionary == now as NSDictionary
        try #require(isSame, "\(event) changed \(before) to \(now) at line \(trace.count)")
    }

    /// Lets the model run until it waits again, and records the scroll step it sent or gave up.
    private func settle() async {
        await drain(30)
        isUnsettled = false
        if h.scroller.stepCount > stepsSent {
            record("SendStep", true)
        } else if wasAutomatic, isCapturing, model.mode == .manual {
            record("SendStep", false)
        }
        stepsSent = h.scroller.stepCount
        wasAutomatic = isCapturing && model.mode == .automatic
        if h.scroller.endQueryDirections.count > questionsAsked { questions.expire(keeping: 1) }
        questionsAsked = h.scroller.endQueryDirections.count
        if !isCapturing {
            appends.expire()
            steps.expire()
            questions.expire()
            if model.state != .reviewing {
                previews.expire()
                assemblies.expire()
            }
        }
        trace[trace.count - 1].state = settledState
    }

    /// Something the model obeys before it returns. Now and then the next command comes before the
    /// tasks this one started get their turn.
    private func command(_ action: String?, _ params: Any..., run: () -> Void) async throws {
        let before = state
        run()
        if let action {
            trace.append(TraceLine(action: action, params: params, state: state))
        } else {
            try requireUnchanged(before, state, after: "a refused command")
        }
        isUnsettled = true
        if chance(2, of: 3) { await settle() }
    }

    /// Something the model takes in on its next turn. With `asks`, the model may ask whether the
    /// page is at its end, and answers for itself while it may not scroll.
    private func event(_ action: String?, _ params: Any..., asks: Bool = false, run: () -> Bool) async throws {
        if isUnsettled { await settle() }
        let before = settledState
        let mayEnd = asks && scrolls
        let counts = run()
        guard let action, counts else {
            await settle()
            return try requireUnchanged(before, settledState, after: "a late answer")
        }
        trace.append(TraceLine(action: action, params: params, state: [:]))
        if action == "StepAnswered", params.first as? String == "off" { wasAutomatic = false }
        await settle()
        if mayEnd, isFinishing || !isCapturing { record("EndAnswered", state: settledState) }
    }

    // MARK: Moves

    private func chance(_ count: Int, of total: Int) -> Bool { Int.random(in: 0..<total, using: &random) < count }

    /// The next thing to happen, likelier to carry the session on than to end it.
    func move() async throws {
        switch Int.random(in: 0..<80, using: &random) {
        case 0: try await leave()
        case 1..<3: try await interrupt()
        case 3: h.settings.update { $0.automaticScrollingEnabled.toggle() }
        case 4: h.accessibility.isTrusted.toggle()
        case 5..<14: try await pressAnything()
        case 14..<30: try await goOn()
        default: try await answer()
        }
    }

    private func goOn() async throws {
        if away {
            try await command("Return") { away = false }
            return
        }
        switch model.state {
        case .idle, .accepted, .canceled, .failed: try await press()
        case .selecting: try await chooseTarget()
        case .armed: try await start()
        case .collecting: break
        case .paused: try await resume()
        case .reviewing: try await accept()
        }
    }

    private func pressAnything() async throws {
        switch Int.random(in: 0..<9, using: &random) {
        case 0: try await press()
        case 1: try await chooseTarget()
        case 2: try await start()
        case 3, 4: try await command(model.state == .collecting && !isFinishing ? "Pause" : nil) { model.pause() }
        case 5: try await resume()
        case 6: try await command(isCapturing && !isFinishing ? "Stop" : nil) { model.stop() }
        case 7: try await accept()
        default:
            if model.state == .reviewing {
                try await command(model.canDiscard ? "Discard" : nil) { model.discard() }
            }
        }
    }

    /// The menu command. A second one waits for the answer to the first (`AppModel`).
    private func press() async throws {
        if isUnsettled { await settle() }
        guard !away, !permission.isAwaited else { return }
        guard !isInterruptible, model.state != .reviewing else {
            return try await event(nil) {
                Task { await model.begin() }
                return true
            }
        }
        h.permission.isGranted = chance(3, of: 4)
        if h.permission.isGranted {
            record("Command")
            try await event("Begin") {
                begin = Task { await model.begin() }
                return true
            }
        } else {
            try await event("Command") {
                begin = Task { await model.begin() }
                return true
            }
        }
    }

    private func chooseTarget() async throws {
        if model.state == .selecting {
            h.settings.update { $0.automaticScrollingEnabled = chance(5, of: 6) }
            h.accessibility.isTrusted = chance(5, of: 6)
        }
        try await command(model.state == .selecting ? "ChooseTarget" : nil) { model.chooseTarget(h.target) }
    }

    private func start() async throws {
        if model.state == .armed { streamStopsAtStart = h.frames.stopCount }
        try await command(model.state == .armed ? "Start" : nil) { model.start() }
    }

    private func resume() async throws {
        try await command(isPaused && !isFinishing ? "Resume" : nil) { model.resume() }
    }

    private func accept() async throws {
        if isUnsettled { await settle() }
        try await event(model.canAccept ? "Accept" : nil) {
            Task { await model.accept() }
            return true
        }
    }

    /// The screen locks or the Mac sleeps: `AppModel` also withdraws a command that still waits.
    private func leave() async throws {
        guard !away else { return }
        let sleeps = chance(1, of: 2)
        try await command("Leave", sleeps && isInterruptible ? "canceled" : "failed") {
            away = true
            begin?.cancel()
            permission.expire()
            if sleeps { model.cancelForSleep() } else { model.interrupt(because: .screenLocked) }
        }
    }

    private func interrupt() async throws {
        switch Int.random(in: 0..<4, using: &random) {
        case 0:
            guard model.state != .reviewing else { return }  // nothing offers Cancel there
            try await command(isInterruptible ? "Interrupt" : nil, "canceled") { model.cancel() }
        case 1:
            try await command(isInterruptible ? "Interrupt" : nil, "failed") {
                model.interrupt(because: .displayChanged)
            }
        case 2:
            try await command(isCapturing || model.state == .armed ? "Interrupt" : nil, "failed") {
                model.targetLost()
            }
        default:
            if isUnsettled { await settle() }
            try await event(isCapturing && !isFinishing ? "Stop" : nil) {
                h.clock.advance(bySeconds: ScrollSessionModelEndingTests.maxSeconds)
                return true
            }
        }
    }

    // MARK: Answers

    private func answer() async throws {
        if isUnsettled { await settle() }
        var waiting: [() async throws -> Void] = []
        if permission.pending.waiterCount > 0 { waiting.append(answerPermission) }
        if h.frames.starts.waiterCount > 0 { waiting.append(openStream) }
        if h.frames.frames.waiterCount > 0 { waiting.append(deliverFrame) }
        if appends.pending.waiterCount > 0 { waiting.append(matchFrame) }
        if steps.pending.waiterCount > 0 { waiting.append(answerStep) }
        if isTimerSet { waiting.append(fireTimer) }
        if questions.pending.waiterCount > 0 { waiting.append(answerQuestion) }
        if previews.pending.waiterCount > 0 { waiting.append(drawPreview) }
        if assemblies.pending.waiterCount > 0 { waiting.append(assemble) }
        try await waiting.randomElement(using: &random)?()
    }

    private func answerPermission() async throws {
        let granted = chance(3, of: 4)
        try await event(granted ? "Begin" : "Denied") { permission.resolve(granted) }
    }

    private func openStream() async throws {
        try await event(nil) { h.frames.starts.resolve(()) }
    }

    private func deliverFrame() async throws {
        if chance(1, of: 40) {
            let canceled = chance(1, of: 2)
            return try await event("Interrupt", canceled ? "canceled" : "failed") {
                h.frames.frames.resolve(.failure(canceled ? .canceled : .displayChanged))
            }
        }
        if model.state == .collecting { questions.expire() }  // the page moved, which answers them
        try await event("Frame") { h.frames.deliver() }
    }

    private func matchFrame() async throws {
        let isFirst = appends.isAwaited && model.acceptedFrames == 0
        let isAtRest = h.stitcher.consecutiveStationary + 1 >= h.stitcher.stationaryFramesForEnd
        let results: [(ScrollAppendResult, String)] = [
            (.accepted(offset: 40), "accepted"), (.accepted(offset: 40), "accepted"),
            (.limitReached(.memory), "limit"), (.ambiguous(.lowConfidence), "ambiguous"),
            (.stationary, isAtRest ? "atRest" : "still"),
        ]
        let weights = isFirst ? [0, 0, 0, 0, 0, 0, 2] : [0, 1, 3, 4, 4, 4, 4, 4, 0, 1]
        let (result, name) = results[weights.randomElement(using: &random) ?? 0]
        h.stitcher.script = [result]
        try await event("Appended", name, asks: name == "atRest") { appends.resolve(()) }
    }

    private func answerStep() async throws {
        let answers: [(AutoScrollStep, String)] = [
            (.scrolled, "scrolled"), (.reachedEnd, "atEnd"), (.targetLost, "targetLost"),
        ]
        let (answer, name) = answers[chance(9, of: 10) ? 0 : chance(1, of: 2) ? 1 : 2]
        h.scroller.steps = [answer]
        let isOff = !h.settings.preferences.automaticScrollingEnabled
        try await event("StepAnswered", isOff ? "off" : name) { steps.resolve(()) }
    }

    private func fireTimer() async throws {
        try await event("TimerFired", asks: true) {
            h.clock.advance(bySeconds: ScrollSessionModelEndingTests.settleSeconds)
            return true
        }
    }

    private func answerQuestion() async throws {
        h.scroller.atEnd = [true, false, nil].randomElement(using: &random) ?? nil
        try await event("EndAnswered") { questions.resolve(()) }
    }

    private func drawPreview() async throws {
        let isDrawn = chance(9, of: 10)
        h.stitcher.previewFails = !isDrawn
        try await event("Previewed", isDrawn) { previews.resolve(()) }
    }

    private func assemble() async throws {
        let fits = chance(3, of: 4)
        h.stitcher.assembleFails = !fits
        try await event("Assembled", fits) { assemblies.resolve(()) }
    }
}
