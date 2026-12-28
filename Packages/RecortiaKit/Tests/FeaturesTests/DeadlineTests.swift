import Testing

@testable import Features

/// A timer can wake late, after an answer that came too late as well, or early, before its time has come:
/// the Mac sleeps, or is busy. The deadline is what counts. So for every kind of work, at every wait, the
/// work ends in the same way whenever its timer wakes.
@Suite("A deadline holds, whenever its timer wakes", .timeLimit(.minutes(5)))
@MainActor
struct DeadlineTests {
    private enum Wake: CaseIterable {
        /// First the timer, then the answers.
        case onTime
        /// First the answers, though the time is over.
        case late
        /// Once too early, and again when the time is over; then the answers.
        case early
        /// Not at all before the answers; the time passes while the work asks macOS for something.
        case duringTheWork
    }

    /// The timers of a scrolling capture say only when to look at the page again, or to stop. All that was seen
    /// until then is kept, so there is no answer that comes too late.
    private static let looksAgain: Set<Work> = [.scrollManually, .scrollAutomatically]

    /// In a process of its own, like `InterruptionTests`.
    @Test("The answer that comes after the deadline is too late, also when the timer has not said so yet")
    func timersThatWakeLateOrEarly() async {
        await #expect(processExitsWith: .success) { await Self.compareEveryWait() }
    }

    @Test("An answer that comes after its deadline changes nothing in the work that was started next")
    func answersOfTheEarlierWork() async {
        await #expect(processExitsWith: .success) { await Self.startAgainAfterEveryDeadline() }
    }

    private static func startAgainAfterEveryDeadline() async {
        var startedAgain: Set<Work> = []
        for work in Work.allCases where !looksAgain.contains(work) {
            for cut in 0..<InterruptionTests.mostAnswers {
                guard let changes = await answerLate(work, after: cut) else { break }
                if changes.isStartedAgain { startedAgain.insert(work) }
                for change in changes.found { Issue.record("\(work), late after \(cut) answers: \(change)") }
            }
        }
        #expect(startedAgain.contains(.maskSensitiveText), "only \(startedAgain)")
    }

    /// Lets the deadline pass, starts the work again, and only then gives the answers the first one waited
    /// for. Nil once the work ends before `cut` answers.
    private static func answerLate(_ work: Work, after cut: Int) async -> (isStartedAgain: Bool, found: [String])? {
        var random = SplitMix64(seed: 1)
        let world = World(work)
        await world.prepare()
        world.start()
        await world.settle()
        for _ in 0..<cut {
            guard let call = world.nextCall(in: .servicesFirst, using: &random) else { break }
            await world.answer(call)
        }
        guard !world.isDone else {
            await world.tearDown()
            return nil
        }
        let services = world.gate.waiting.filter { $0.duration == nil }
        for timer in world.gate.waiting where timer.duration != nil { await world.answer(timer) }
        guard !services.isEmpty, world.isDone else {
            await world.tearDown()
            return (false, [])
        }
        world.start()
        await world.settle()
        let isStartedAgain = !world.isDone
        let before = PublicState(world), leaks = world.leaks.count
        for call in services { await world.answer(call) }
        var found = world.leaks.dropFirst(leaks).map { "then \($0)" }
        for change in PublicState(world).changes(from: before) {
            found.append("\(change.name) changed from \(change.old) to \(change.value)")
        }
        await world.tearDown()
        return (isStartedAgain, isStartedAgain ? found : [])
    }

    private static func compareEveryWait() async {
        var compared: Set<Work> = []
        for work in Work.allCases where !looksAgain.contains(work) {
            for cut in 0..<InterruptionTests.mostAnswers {
                guard let timers = await run(work, .onTime, timer: nil, after: cut) else { break }
                for timer in 0..<timers.did.count {
                    guard let expected = await run(work, .onTime, timer: timer, after: cut) else { continue }
                    for wake in [Wake.late, .early, .duringTheWork] {
                        var ended = await run(work, wake, timer: timer, after: cut)
                        // On a busy Mac, what another thread sends can be late. A defect happens every time.
                        if ended?.differs(from: expected, wake) != nil {
                            ended = await run(work, wake, timer: timer, after: cut)
                        }
                        compared.insert(work)
                        guard let difference = ended?.differs(from: expected, wake) else { continue }
                        Issue.record("\(work), after \(cut) answers, \(timers.did[timer]) woke \(wake): \(difference)")
                    }
                }
            }
        }
        #expect(compared.isSuperset(of: [.maskSensitiveText, .captureFrozenRegion]), "only \(compared)")
    }

    private struct Ending {
        var did: [String]
        /// What was shown when the timer had done its part, before any answer came.
        var shown: [String: String] = [:]
        /// False when the work asked macOS for nothing that could have taken the time.
        var timePassed = true

        func differs(from expected: Ending, _ wake: Wake) -> String? {
            guard timePassed else { return nil }
            if did != expected.did { return "\(did) instead of \(expected.did)" }
            guard wake == .early, let name = shown.keys.sorted().first(where: { shown[$0] != expected.shown[$0] })
            else { return nil }
            return "\(name) is \(shown[name] ?? "") instead of \(expected.shown[name] ?? "")"
        }
    }

    /// What the work did, or with `timer` nil the timers that wait together with a service. Nil once the work
    /// ends before `cut` answers.
    private static func run(_ work: Work, _ wake: Wake, timer: Int?, after cut: Int) async -> Ending? {
        var random = SplitMix64(seed: 1)
        let world = World(work)
        await world.prepare()
        world.start()
        await world.settle()
        for _ in 0..<cut {
            guard let call = world.nextCall(in: .servicesFirst, using: &random) else { break }
            await world.answer(call)
        }
        let waiting = world.gate.waiting
        let timers = waiting.filter { $0.duration != nil }, services = waiting.filter { $0.duration == nil }
        guard !world.isDone else {
            await world.tearDown()
            return nil
        }
        guard let timer, !services.isEmpty else {
            await world.tearDown()
            return Ending(did: services.isEmpty ? [] : timers.map { "the timer of \($0.duration ?? .zero)" })
        }
        let duration = timers[timer].duration ?? .zero
        switch wake {
        case .onTime: await world.answer(timers[timer])
        case .duringTheWork: world.services.whileAskingForDisplays = { [clock = world.clock] in clock.pass(duration) }
        case .late: world.clock.pass(duration)
        case .early:
            await world.answer(timers[timer], with: .early)
            world.clock.pass(duration)
            let again = world.gate.waiting.filter { call in
                call.duration != nil && !timers.contains { $0.id == call.id }
            }
            for call in again { await world.answer(call) }
        }
        let shown = PublicState(world).outline, time = world.clock.uptime()
        for call in services { await world.answer(call) }
        if wake == .late { await world.answer(timers[timer]) }
        for _ in 0..<60 {
            guard let call = world.nextCall(in: .servicesFirst, using: &random) else { break }
            await world.answer(call)
        }
        let ending = Ending(
            did: world.results.sorted(), shown: shown,
            timePassed: wake != .duringTheWork || world.clock.uptime() >= time + duration)
        await world.tearDown()
        return ending
    }
}
