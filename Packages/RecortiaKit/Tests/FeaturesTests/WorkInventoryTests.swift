import Foundation
import Testing

@testable import Features

/// Reads from the sources what `InterruptionTests` must cover, so that new work cannot stay out of it:
/// every public async function of Features, every async service call, and every task that a model or
/// the app keeps. What stays out has a reason here. A reason that nobody needs any more fails too.
@Suite("Every kind of work is interrupted somewhere, or says why not")
@MainActor
struct WorkInventoryTests {
    /// Public async functions that no `Work` calls.
    private static let entryPointsWithoutWork: [String: String] = [
        "archive": "the file copy itself; Work.libraryCopy holds the permission it writes under",
        "check": "an update check has nothing of a capture",
        "delete": "Diagnostics removes its log",
        "existingFiles": "Diagnostics lists its log files",
        "fileExists": "Diagnostics looks for its log",
        "flush": "Diagnostics waits for lines already logged",
        "load": "About reads the version and the licenses",
        "loadThumbnail": "a Library row draws its own file (LibraryThumbnail.tla)",
        "makeCarouselSnapshots": "what exportCarouselSlices asks the exporter for",
        "openRequests": "calls openFiles for each request",
        "reloadOffMain": "lists Library rows only while the folder and listing revision still match",
    ]

    /// Async service calls that no `Work` waits for.
    private static let serviceCallsWithoutWork: [String: String] = [
        "checkForUpdates": "an update check has nothing of a capture"
    ]

    /// Tasks the models keep that no `Work` starts.
    private static let modelTasksWithoutWork: [String: String] = [
        "colorPickTask": "reads one color under the pointer; the editor ends it on close",
        "tail": "Diagnostics writes its lines in order",
    ]

    /// Every task the app keeps: the call in `AppModel.stopUnattendedWork` that ends it, or why it goes on.
    private static let appTasks: [String: AppTask] = [
        "App/AppModel.swift scrollingCaptureStart": .ends(by: "scrollingCaptureStart?.cancel()"),
        "App/AppModel.swift pendingAutomaticExports": .ends(by: "cancelPendingAutomaticExports()"),
        "App/CaptureMenu.swift pendingChoice": .ends(by: "captureMenu.dropPendingChoice()"),
        "App/AppModel.swift heldShortcutWatch": .goesOn("only asks whether another app gave a shortcut back"),
        "Pins/PinPanels.swift hoverFade": .goesOn("fades the buttons of a pin"),
        "Editor/EditorInspectorControls.swift pending": .goesOn("draws the previews of the framing recipes"),
    ]

    /// Functions of `AppModel` that start a task without counting it, so that Recortia can quit in between.
    private static let tasksQuitDoesNotWaitFor: [String: String] = [
        "chooseImageFile": "its panel keeps the app in use, and importImage counts the rest",
        "decideQuit": "is the decision",
        "observeShortcutReleases": "reads the shortcuts again",
        "perform": "looks for an update or opens the page for a report",
        "prepareCaptureWindows": "builds windows for the next capture",
        "startScrollingCapture": "Quit reads scrollingCaptureStart itself",
        "watchHeldShortcuts": "asks whether another app gave a shortcut back",
        "wire": "opens a pin, whose window is open",
    ]

    private enum AppTask {
        case ends(by: String)
        case goesOn(String)
    }

    @Test("Every public async function of Features is work that gets interrupted")
    func entryPoints() throws {
        let world = try #require(SwiftSource.files(in: Self.tests)["Support/World.swift"])
        var expected: Set<String> = []
        for (file, source) in try SwiftSource.files(in: Self.sources) where file != "LiveSensitiveText.swift" {
            expected.formUnion(SwiftSource.functions(in: source).filter { $0.isPublic && $0.isAsync }.map(\.name))
        }
        try #require(expected.isSuperset(of: ["export", "stitchSelected", "openFiles", "pin"]), "the scan works")
        let missing = expected.filter { !world.contains(".\($0)(") }
        Self.expect(missing, haveReasonsIn: Self.entryPointsWithoutWork)
    }

    @Test("Every service call and every kept task runs in some work that gets interrupted")
    func serviceCallsAndTasks() async throws {
        var calls: Set<String> = []
        var tasks: Set<String> = []
        for work in Work.allCases {
            for order in World.Order.allCases {
                var random = SplitMix64(seed: order == .random ? 1 : 2)
                let world = World(work)
                await world.prepare()
                world.start()
                await world.settle()
                for _ in 0..<InterruptionTests.mostAnswers {
                    calls.formUnion(world.gate.waiting.map(\.name))
                    for (path, _) in ObjectGraph(world).tasks {
                        tasks.formUnion(path.split(whereSeparator: { "._".contains($0) }).map(String.init))
                    }
                    guard let call = world.nextCall(in: order, using: &random) else { break }
                    await world.answer(call)
                }
                await world.tearDown()
            }
        }
        let sources = try SwiftSource.files(in: Self.sources)
        let services = sources.values.flatMap { source in
            source.matches(of: /public protocol \w+[^{]*\{(.*?)\n\}/.dotMatchesNewlines()).flatMap {
                SwiftSource.functions(in: String($0.output.1)).filter(\.isAsync).map(\.name)
            }
        }
        try #require(Set(services).isSuperset(of: ["capture", "makeCarouselSnapshots", "deliver"]), "the scan works")
        Self.expect(Set(services).subtracting(calls), haveReasonsIn: Self.serviceCallsWithoutWork)
        let kept = Set(sources.values.flatMap(SwiftSource.storedTasks))
        try #require(kept.isSuperset(of: ["snapshotTask", "expiry", "recognitionTask"]), "the scan works")
        Self.expect(kept.subtracting(tasks), haveReasonsIn: Self.modelTasksWithoutWork)
    }

    @Test("A lock and sleep end every task the app keeps, or it says why it goes on")
    func appTasks() throws {
        let app = try SwiftSource.files(in: "RecortiaApp").filter { !$0.key.hasPrefix("E2E/") }
        let kept = app.flatMap { file, source in SwiftSource.storedTasks(in: source).map { "\(file) \($0)" } }
        Self.expect(Set(kept), haveReasonsIn: Self.appTasks)
        let stop = try #require(
            app["App/AppModel.swift"]?.firstMatch(of: /func stopUnattendedWork\(.*?\n    \}/.dotMatchesNewlines())
        ).output
        #expect(stop.contains("UnattendedWork("), "the app ends the features' work through the list the tests use")
        for (task, end) in Self.appTasks {
            if case .ends(let call) = end { #expect(stop.contains(call), "nothing ends \(task)") }
        }
    }

    @Test("Quit after the last window waits for every task that AppModel starts, or it says why not")
    func quitWaits() throws {
        let app = try #require(SwiftSource.files(in: "RecortiaApp")["App/AppModel.swift"])
        let functions = app.split(separator: /\bfunc\s+/).dropFirst().filter { $0.contains(/\bTask(?:\.\w+)?\s*[({]/) }
        try #require(functions.count > 8, "the scan works")
        let uncounted = functions.filter { !$0.contains("InFlight += 1") }.map { String($0.prefix { $0 != "(" }) }
        Self.expect(Set(uncounted), haveReasonsIn: Self.tasksQuitDoesNotWaitFor)
        let decision = try #require(functions.first { $0.hasPrefix("decideQuit(") })
        for counter in Set(app.matches(of: /\b(\w+InFlight) \+= 1/).map(\.output.1)) {
            #expect(decision.contains(counter), "nobody waits for \(counter)")
        }
    }

    private static func expect<Reason>(_ uncovered: Set<String>, haveReasonsIn reasons: [String: Reason]) {
        let new = uncovered.subtracting(reasons.keys).sorted()
        #expect(new.isEmpty, "no test interrupts \(new): add a Work to World.swift, or a reason here")
        let old = Set(reasons.keys).subtracting(uncovered).sorted()
        #expect(old.isEmpty, "the reasons for \(old) are no longer needed")
    }

    private static let sources = "Packages/RecortiaKit/Sources/Features"
    private static let tests = "Packages/RecortiaKit/Tests/FeaturesTests"
}
