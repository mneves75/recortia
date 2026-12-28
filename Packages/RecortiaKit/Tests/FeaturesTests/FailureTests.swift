import Testing

@testable import Features

/// Lets each service call of each kind of work fail once. The person must be told, unless the work
/// still did all it does without the failure (FR-07, PERM-02).
@Suite("Every service failure is told, or changes nothing", .timeLimit(.minutes(5)))
@MainActor
struct FailureTests {
    /// Answers that are no failure, and why.
    private static let quiet: [String: String] = [
        "thumbnailSaveOptimized chooseDestination": "the person closed the save panel",
        "keepClosedCapture renderBase": "the editor whose window could not be drawn is closed",
    ]

    /// In a process of its own, like `InterruptionTests`.
    @Test("A failed service call never ends work in silence")
    func failureIsTold() async {
        await #expect(processExitsWith: .success) {
            for work in Work.allCases { try await Self.failEachCall(of: work) }
        }
    }

    private static func failEachCall(of work: Work) async throws {
        let whole = try #require(await run(work, failing: nil))
        try #require(
            whole.isOver && !whole.wasTold && whole.results != whole.before,
            "\(work) must do something when nothing fails, or this test and InterruptionTests prove nothing")
        for failing in [Failing.held, Failing.immediate] {
            for number in 0..<InterruptionTests.mostAnswers {
                guard let first = await run(work, failing: failing(number)) else { break }
                guard isSilent(first, unlike: whole, work) else { continue }
                // On a busy Mac, what another thread sends can be late: look again, for much longer.
                guard let run = await run(work, failing: failing(number), isPatient: true), let call = run.failed,
                    isSilent(run, unlike: whole, work)
                else { continue }
                Issue.record(
                    """
                    \(work): \(call) failed and nobody was told: \(run.results) instead of \(whole.results), \
                    over: \(run.isOver)
                    """)
            }
        }
    }

    private static func isSilent(_ run: Run, unlike whole: Run, _ work: Work) -> Bool {
        guard let call = run.failed, !run.wasTold else { return false }
        return (run.results != whole.results || !run.isOver) && quiet["\(work) \(call)"] == nil
    }

    /// Which service call fails, counted from the start of the work.
    private enum Failing {
        /// One that the work waits for.
        case held(Int)
        /// One that answers in the same turn.
        case immediate(Int)
    }

    /// Longer than anybody looks at work that ended without a word.
    private static let patience: Duration = .seconds(10)

    private struct Run {
        var failed: String?
        let before: [String]
        let results: [String]
        let wasTold: Bool
        let isOver: Bool
    }

    /// Nil when the work makes no such call.
    private static func run(_ work: Work, failing: Failing?, isPatient: Bool = false) async -> Run? {
        var random = SplitMix64(seed: 1)
        let world = World(work)
        await world.prepare()
        let before = world.results
        var failingAnswer: Int?
        switch failing {
        case .held(let number): failingAnswer = number
        case .immediate(let number): world.gate.refusedImmediateCall = number
        case nil: break
        }
        world.start()
        await world.settle()
        var failed: String?
        var answered = 0
        var looksLeft = isPatient ? 400 : 0
        for _ in 0..<(60 + looksLeft) {
            if let number = world.gate.refusedImmediateCall, number < world.gate.immediate.count {
                failed = world.gate.immediate[number]
            }
            guard let call = world.nextCall(in: .servicesFirst, using: &random) else { break }
            if failed != nil, let duration = call.duration, duration > patience {
                guard looksLeft > 0 else { break }
                looksLeft -= 1
                try? await Task.sleep(for: .milliseconds(5))
                await drain(24)
                continue
            }
            let fails = call.duration == nil && answered == failingAnswer
            if fails { failed = call.name }
            if call.duration == nil { answered += 1 }
            await world.answer(call, with: fails ? .failure : .success)
        }
        let run = Run(
            failed: failed, before: before, results: world.results, wasTold: await world.wasTold, isOver: world.isDone)
        await world.tearDown()
        return failing != nil && failed == nil ? nil : run
    }
}
