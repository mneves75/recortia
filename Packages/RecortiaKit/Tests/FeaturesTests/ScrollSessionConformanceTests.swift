import Domain
import Foundation
import Imaging
import Testing

@testable import Features

@Suite("ScrollSessionModel follows ScrollSession.tla (FR-10, PERM-02)")
@MainActor
struct ScrollSessionConformanceTests {
    @Test("Whatever happens in any state the model can reach is a step of the spec")
    func everyMoveFollowsTheSpec() async throws {
        let run = ScrollRun()
        try await run.tryEverything()
        #expect(
            Set(run.trace.compactMap(\.action)) == [
                "Command", "Begin", "Denied", "ChooseTarget", "Start", "Pause", "Resume", "Stop", "Interrupt",
                "Leave", "Return", "Frame", "Appended", "SendStep", "StepAnswered", "TimerFired", "EndAnswered",
                "Previewed", "Accept", "Assembled", "Discard",
            ])
        try await SpecTrace.check(run.trace, against: "ScrollSession")
    }
}

/// The answers one fake holds back. It gives them in the order they were asked for. Late ones no longer
/// count: their session ended, or a newer question replaced them.
@MainActor
private final class Held<Value: Sendable> {
    private let pending: Pending<Value>
    private var late = 0

    init(_ pending: Pending<Value>) { self.pending = pending }

    var isAwaited: Bool { pending.waiterCount > late }

    func expire(keeping newest: Int = 0) { late = max(late, pending.waiterCount - newest) }

    /// Gives every late answer; false when there is none.
    func giveLate(_ value: Value) -> Bool {
        defer { late = 0 }
        for _ in 0..<late { pending.resolve(value) }
        return late > 0
    }

    func give(_ value: Value) { pending.resolve(value) }
}

/// What shows of the model, in the words of the spec. Nil: the spec's value cannot be told from it.
private struct Sight: Hashable {
    var away: Bool
    var phase: String
    var automatic: Bool?
    var kept: Bool?
    var finish: Bool?
    // The rest shows once the model waits for its next answer.
    var command: Bool?
    var append: Bool?
    var timer: Bool?
    var step: String?
    var asked: String?
    var review: String?

    var spec: [String: Any] {
        var session: [String: Any] = ["phase": phase, "...": 0]
        session["automatic"] = automatic
        session["kept"] = kept
        session["finish"] = finish
        session["append"] = append
        session["timer"] = timer
        session["step"] = step
        session["asked"] = asked
        session["review"] = review
        var all: [String: Any] = ["away": away, "s": session]
        all["command"] = command
        return all
    }
}

/// Drives the real model through everything that can happen to it, and records each move under its
/// name in the spec.
///
/// The fakes hold every answer back, so a frame, a scroll step or a preview settles before or after
/// any command, even after the session that asked for it. A command the model must refuse and an
/// answer that comes too late have no name: the run checks that they change nothing.
@MainActor
private final class ScrollRun {
    /// In the order they are tried: what ends a capture comes last, because it takes a new one to
    /// get back.
    private enum Move: CaseIterable {
        /// The tasks a command started get their turn. Another command can come before that.
        case turn
        /// Everything the model must refuse in this state: late answers, then commands.
        case refusals
        case unlock, press, pressUnpermitted, permit, deny
        case chooseAutomatic, chooseManual, start, openStream, frame
        case matches, isStill, isAtRest, isUnclear, isOverLimit
        case scrolls, isAtEnd, losesTarget
        case timerFires, pageStops, questionIsAnswered
        case pause, resume, turnSettingOff, revokeTrust
        case draws, cannotDraw, accept, assembles, cannotAssemble, discard
        case stop, timeRunsOut
        case cancel, displayChanges, targetGoes, lock, sleep, streamEnds, streamFails
    }

    /// What the model waits for from the auto scroller. The frame loop, the timer and a Resume each ask
    /// in a task of their own.
    private struct Request: Hashable {
        var origin: Origin
        /// A Pause or Resume came after it.
        var isStale = false
    }
    private enum Origin { case frame, timer, command }

    /// What this run can tell apart: the model's state, and what it remembers besides.
    private struct Place: Hashable {
        var sight: Sight
        var isStreamOpen = false
        var step: Request?
        var question: Request?
        /// Recortia may scroll: the setting is on and Accessibility is granted.
        var isAllowed = true
        /// The command whose tasks have not had their turn.
        var unsettled: Move?
    }

    private(set) var trace: [TraceLine] = []

    private let h = ScrollHarness(trusted: true, automaticPreference: true)
    private var model: ScrollSessionModel { h.model }
    private var exploration = Exploration<Place, Move>()
    private var place: Place
    private var away = false
    private var begin: Task<Bool, Never>?
    private var wasAutomatic = false
    private var stepsSent = 0
    private var questionsAsked = 0
    private var streamStopsAtStart = 0

    private let permission: Held<Bool>
    private let starts: Held<Void>
    private let appends: Held<Void>
    private let steps: Held<Void>
    private let questions: Held<Void>
    private let previews: Held<Void>
    private let assemblies: Held<Void>

    init() {
        let requests = Pending<Bool>()
        h.permission.pendingRequest = requests
        h.frames.holdStarts = true
        h.stitcher.holdAppends = true
        h.stitcher.holdPreview = true
        h.stitcher.holdAssembles = true
        h.scroller.holdSteps = true
        h.scroller.holdEndQueries = true
        permission = Held(requests)
        starts = Held(h.frames.starts)
        appends = Held(h.stitcher.appends)
        steps = Held(h.scroller.pendingSteps)
        questions = Held(h.scroller.pendingEndQueries)
        previews = Held(h.stitcher.previews)
        assemblies = Held(h.stitcher.assembles)
        place = Place(sight: Sight(away: false, phase: "idle", command: false))
        trace = [TraceLine(action: nil, params: [], state: place.sight.spec)]
    }

    // MARK: The model's state

    private var isPaused: Bool {
        if case .paused = model.state { true } else { false }
    }
    private var isCapturing: Bool { model.state == .collecting || isPaused }
    private var isInterruptible: Bool { isCapturing || model.state == .selecting || model.state == .armed }
    /// A Stop or a limit stopped the stream, but waits for the frame that is being matched.
    private var isFinishing: Bool { isCapturing && h.frames.stopCount > streamStopsAtStart }
    private var isScrolling: Bool { model.state == .collecting && model.mode == .automatic && !isFinishing }
    /// The other sleeper is the time limit.
    private var isTimerSet: Bool { isCapturing && h.clock.pendingSleepCount == 2 }
    private var isAllowed: Bool {
        h.settings.preferences.automaticScrollingEnabled && h.accessibility.isTrusted
    }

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
    private var sight: Sight {
        Sight(
            away: away, phase: phase,
            automatic: isCapturing || model.state == .armed ? model.mode == .automatic : nil,
            kept: isCapturing || model.state == .reviewing ? model.acceptedFrames > 0 : nil,
            finish: isCapturing ? isFinishing : nil)
    }

    /// The same and more, once the model waits for its next answer.
    private var settledSight: Sight {
        var all = sight
        all.command = permission.isAwaited
        if isCapturing {
            all.append = appends.isAwaited
            all.timer = isTimerSet
        }
        if isScrolling, !steps.isAwaited { all.step = "none" }
        if isScrolling, !questions.isAwaited { all.asked = "none" }
        if model.state == .reviewing { all.review = review }
        return all
    }

    // MARK: Trying everything

    /// Takes about 10,000 moves through 214 places. When a change needs far more, `Place` tells apart
    /// what does not matter.
    func tryEverything() async throws {
        while let move = exploration.next(from: place, moves: possibleMoves) {
            let start = place
            try await make(move)
            exploration.learn(move, from: start, to: place)
            try #require(trace.count < 40_000, "\(exploration.placeCount) places and still more to try")
        }
        #expect(exploration.untriedCount == 0, "some moves are in places that no known way leads to")
    }

    /// Everything that can happen here. Whatever ends a capture ends it in every place, so each place
    /// tries one way to stop it and one to interrupt it, in turn.
    private var possibleMoves: [Move] {
        var moves = Move.allCases.filter(isPossible)
        guard isCapturing else { return moves }
        for endings in [
            [.stop, .timeRunsOut],
            [.cancel, .displayChanges, .targetGoes, .lock, .sleep, .streamEnds, .streamFails],
        ] as [[Move]] {
            let possible = moves.filter(endings.contains)
            guard !possible.isEmpty else { continue }
            let chosen = possible[exploration.placeCount % possible.count]
            moves.removeAll { endings.contains($0) && $0 != chosen }
        }
        return moves
    }

    private func isPossible(_ move: Move) -> Bool {
        if place.unsettled != nil { return move == .turn || specAction(of: move) != nil }
        return switch move {
        case .turn: false
        case .refusals: true
        case .press, .pressUnpermitted: canBegin
        case .permit, .deny: permission.isAwaited
        case .openStream: starts.isAwaited
        case .frame, .streamEnds, .streamFails: h.frames.frames.waiterCount > 0
        case .matches, .isOverLimit: appends.isAwaited
        case .isStill, .isAtRest, .isUnclear: appends.isAwaited && model.acceptedFrames > 0  // a first view matches
        case .scrolls, .isAtEnd, .losesTarget: steps.isAwaited
        case .timerFires, .pageStops: isTimerSet
        case .timeRunsOut: isCapturing && !isFinishing
        case .questionIsAnswered: questions.isAwaited
        case .turnSettingOff, .revokeTrust: isScrolling && isAllowed
        case .draws, .cannotDraw: previews.isAwaited
        case .accept: model.canAccept
        case .assembles, .cannotAssemble: assemblies.isAwaited
        default: place.isAllowed && specAction(of: move) != nil  // a command does not depend on `isAllowed`
        }
    }

    /// `AppModel` drops a command while the first one waits for the permission.
    private var canBegin: Bool { !away && !permission.isAwaited && !isInterruptible && model.state != .reviewing }

    /// The step of the spec that a command is in this state; nil when the model must refuse it.
    private func specAction(of command: Move) -> String? {
        switch command {
        case .chooseAutomatic, .chooseManual: model.state == .selecting ? "ChooseTarget" : nil
        case .start: model.state == .armed ? "Start" : nil
        case .pause: model.state == .collecting && !isFinishing ? "Pause" : nil
        case .resume: isPaused && !isFinishing ? "Resume" : nil
        case .stop: isCapturing && !isFinishing ? "Stop" : nil
        case .discard: model.state == .reviewing && model.canDiscard ? "Discard" : nil
        case .cancel, .displayChanges: isInterruptible ? "Interrupt" : nil
        case .targetGoes: isCapturing || model.state == .armed ? "Interrupt" : nil
        case .lock, .sleep: away ? nil : "Leave"
        case .unlock: away ? "Return" : nil
        default: nil
        }
    }

    private func make(_ move: Move) async throws {
        switch move {
        case .turn: await settle()
        case .refusals:
            try await giveEveryLateAnswer()
            try await requireNoChange { refuse() }
        case .chooseAutomatic, .chooseManual:
            h.accessibility.isTrusted = true
            h.settings.update { $0.automaticScrollingEnabled = move == .chooseAutomatic }
            await command(move, move == .chooseAutomatic) { model.chooseTarget(h.target) }
        case .start:
            streamStopsAtStart = h.frames.stopCount
            await command(move) { model.start() }
        case .pause: await command(move) { model.pause() }
        case .resume: await command(move) { model.resume() }
        case .stop: await command(move) { model.stop() }
        case .discard: await command(move) { model.discard() }
        case .cancel: await command(move, "canceled") { model.cancel() }
        case .displayChanges: await command(move, "failed") { model.interrupt(because: .displayChanged) }
        case .targetGoes: await command(move, "failed") { model.targetLost() }
        case .lock, .sleep:
            // `AppModel` also withdraws a command that still waits.
            await command(move, move == .sleep && isInterruptible ? "canceled" : "failed") {
                away = true
                begin?.cancel()
                permission.expire()
                if move == .sleep { model.cancelForSleep() } else { model.interrupt(because: .screenLocked) }
            }
        case .unlock: await command(move) { away = false }
        case .turnSettingOff:
            h.settings.update { $0.automaticScrollingEnabled = false }
            updatePlace()
        case .revokeTrust:
            h.accessibility.isTrusted = false
            updatePlace()
        case .press, .pressUnpermitted:
            h.permission.isGranted = move == .press
            if move == .press { record("Command") }
            await event(move == .press ? "Begin" : "Command") { begin = Task { await model.begin() } }
        case .accept: await event("Accept") { Task { await model.accept() } }
        case .permit, .deny:
            try await answer(permission, move == .permit, as: move == .permit ? "Begin" : "Denied")
        case .openStream:
            // No step of the spec: the first frame can take as long as it likes.
            try await requireNoChange(late: starts.giveLate(())) {}
            try await requireNoChange { starts.give(()) }
        case .frame:
            if model.state == .collecting { questions.expire() }  // the page moved, which answers them
            await event("Frame") { h.frames.deliver() }
        case .streamEnds: await event("Interrupt", "canceled") { h.frames.frames.resolve(.failure(.canceled)) }
        case .streamFails: await event("Interrupt", "failed") { h.frames.frames.resolve(.failure(.displayChanged)) }
        case .matches: try await match(.accepted(offset: 40), "accepted")
        case .isStill, .isAtRest:
            h.stitcher.stationaryFramesForEnd = move == .isAtRest ? 1 : .max
            try await match(.stationary, move == .isAtRest ? "atRest" : "still")
        case .isUnclear: try await match(.ambiguous(.lowConfidence), "ambiguous")
        case .isOverLimit: try await match(.limitReached(.memory), "limit")
        case .scrolls: try await answerStep(.scrolled, "scrolled")
        case .isAtEnd: try await answerStep(.reachedEnd, "atEnd")
        case .losesTarget: try await answerStep(.targetLost, "targetLost")
        case .timerFires: await fireTimer()
        case .pageStops:
            // After a few steps that bring no frame, the model asks whether the page is at its end.
            while isTimerSet {
                await fireTimer()
                if steps.isAwaited { try await answerStep(.scrolled, "scrolled") }
            }
        case .timeRunsOut: await event("Stop") { h.clock.advance(bySeconds: ScrollSessionModelEndingTests.maxSeconds) }
        case .questionIsAnswered: try await answer(questions, (), as: "EndAnswered")
        case .draws, .cannotDraw:
            h.stitcher.previewFails = move == .cannotDraw
            try await answer(previews, (), as: "Previewed", move == .draws)
        case .assembles, .cannotAssemble:
            h.stitcher.assembleFails = move == .cannotAssemble
            try await answer(assemblies, (), as: "Assembled", move == .assembles)
        }
    }

    /// Gives every command the model must refuse now. A menu item or a button can be a moment late.
    private func refuse() {
        if model.state != .selecting { model.chooseTarget(h.target) }
        if model.state != .armed { model.start() }
        if specAction(of: .pause) == nil { model.pause() }
        if specAction(of: .resume) == nil { model.resume() }
        if specAction(of: .stop) == nil { model.stop() }
        if model.state == .reviewing, !model.canDiscard { model.discard() }
        if !isInterruptible {
            if model.state != .reviewing { model.cancel() }  // nothing offers Cancel in a review
            model.interrupt(because: .displayChanged)
            model.targetLost()
        }
        if isInterruptible || model.state == .reviewing { Task { await model.begin() } }
        if !model.canAccept { Task { await model.accept() } }
    }

    private func match(_ result: ScrollAppendResult, _ name: String) async throws {
        try await answer(appends, (), as: "Appended", name, origin: .frame, mayEnd: name == "atRest") {
            h.stitcher.script = [result]
        }
    }

    private func answerStep(_ answer: AutoScrollStep, _ name: String) async throws {
        let isOff = !h.settings.preferences.automaticScrollingEnabled
        try await self.answer(steps, (), as: "StepAnswered", isOff ? "off" : name) {
            h.scroller.steps = [answer]
            if isOff { wasAutomatic = false }  // the step says so itself
        }
    }

    private func fireTimer() async {
        await event("TimerFired", origin: .timer, mayEnd: true) {
            h.clock.advance(bySeconds: ScrollSessionModelEndingTests.settleSeconds)
        }
    }

    private func giveEveryLateAnswer() async throws {
        let given = [
            permission.giveLate(true), starts.giveLate(()), appends.giveLate(()), steps.giveLate(()),
            questions.giveLate(()), previews.giveLate(()), assemblies.giveLate(()),
        ]
        try await requireNoChange(late: given.contains(true)) {}
    }

    // MARK: Recording

    private func record(_ action: String, _ param: Any? = nil, state: [String: Any] = [:]) {
        trace.append(TraceLine(action: action, params: param.map { [$0] } ?? [], state: state))
    }

    /// Something the model obeys before it returns.
    private func command(_ move: Move, _ param: Any? = nil, run: () -> Void) async {
        guard let action = specAction(of: move) else { return }
        let isSecond = place.unsettled != nil
        if move == .pause || move == .resume {
            place.step?.isStale = true
            place.question?.isStale = true
        }
        run()
        record(action, param, state: sight.spec)
        if !isSecond, move == .start || move == .resume || move == .stop {
            place.unsettled = move
        } else {
            await settle()
        }
    }

    /// Gives the model an answer it waits for. Before that come the ones asked for by sessions that
    /// are over, which must change nothing.
    private func answer<Value>(
        _ held: Held<Value>, _ value: Value, as action: String, _ param: Any? = nil,
        origin: Origin = .command, mayEnd: Bool = false, script: () -> Void = {}
    ) async throws {
        try await requireNoChange(late: held.giveLate(value)) {}
        script()
        await event(action, param, origin: origin, mayEnd: mayEnd) { held.give(value) }
    }

    /// Something the model takes in on its next turn. With `mayEnd`, the model may ask whether the page
    /// is at its end, and answers for itself while it may not scroll.
    private func event(
        _ action: String, _ param: Any? = nil, origin: Origin = .command, mayEnd: Bool = false, run: () -> Void
    ) async {
        let wasScrolling = isScrolling
        run()
        record(action, param)
        await settle(after: origin, mayHaveEnded: mayEnd && wasScrolling)
    }

    /// A refused command, or an answer that comes too late.
    private func requireNoChange(late: Bool = true, run: () -> Void) async throws {
        guard late else { return }
        let before = place.sight
        run()
        await settle()
        let isSame = before == place.sight
        try #require(
            isSame, "a refused command or a late answer counted, after \(trace.suffix(12).compactMap(\.action))")
    }

    /// Lets the model run until it waits again, and records what it did by itself.
    private func settle(after origin: Origin = .command, mayHaveEnded: Bool = false) async {
        await drain(8)  // too few turns would show: the recorded state would not be the spec's
        if h.scroller.stepCount > stepsSent {
            record("SendStep", true)
            place.step = Request(origin: origin)
        } else if wasAutomatic, isCapturing, model.mode == .manual {
            record("SendStep", false)
        } else if mayHaveEnded, isFinishing || !isCapturing {
            record("EndAnswered")
        }
        stepsSent = h.scroller.stepCount
        wasAutomatic = isCapturing && model.mode == .automatic
        if h.scroller.endQueryDirections.count > questionsAsked {
            if place.question?.isStale == true { questions.expire(keeping: 1) }
            place.question = Request(origin: origin)
        }
        questionsAsked = h.scroller.endQueryDirections.count
        if !isCapturing {
            starts.expire()
            appends.expire()
            steps.expire()
            questions.expire()
            if model.state != .reviewing {
                previews.expire()
                assemblies.expire()
            }
        }
        trace[trace.count - 1].state = settledSight.spec
        updatePlace()
    }

    private func updatePlace() {
        place.sight = settledSight
        place.unsettled = nil
        place.isStreamOpen = h.frames.frames.waiterCount > 0
        if !steps.isAwaited { place.step = nil }
        if !questions.isAwaited { place.question = nil }
        place.isAllowed = isAllowed || !(isCapturing && model.mode == .automatic)
    }
}
