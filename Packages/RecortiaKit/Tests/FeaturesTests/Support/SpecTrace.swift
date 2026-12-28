import Foundation
import Testing

/// One observation of a run: what happened, by its name in the spec, and the state after it.
/// Whatever a line leaves out is not checked.
struct TraceLine {
    let action: String?
    let params: [Any]
    var state: [String: Any]

    fileprivate func json() throws -> Data {
        var line: [String: Any] = ["state": state]
        line["action"] = action
        if !params.isEmpty { line["params"] = params }
        return try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
    }
}

/// A step of a spec, by its name there, and what the test saw right after it when more steps follow.
struct SpecStep {
    let action: String
    let params: [Any]
    let state: [String: Any]

    init(_ action: String, _ params: Any..., state: [String: Any] = [:]) {
        self.action = action
        self.params = params
        self.state = state
    }
}

/// Swift code that a spec describes: the real object with its fakes, or a value that holds a state
/// machine and what its caller keeps beside it. Every place must lead back to every other.
@MainActor
protocol SpecSystem {
    associatedtype Move: Hashable
    /// What can be tried in this state, also what the code must refuse.
    var moves: [Move] { get }
    /// The spec's variables, as far as they show.
    var state: [String: AnyHashable] { get }
    /// All that the test can tell apart: the state, unless the system remembers more.
    var place: AnyHashable { get }
    /// Makes a move. Returns the steps it is in the spec, or none for one that must change nothing there.
    mutating func make(_ move: Move) async throws -> [SpecStep]
}

extension SpecSystem {
    var place: AnyHashable { state }
}

/// Checks a recorded run of the Swift code against specs/tla with `everystate conform`.
enum SpecTrace {
    private static let specs = (0..<6).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
        url.deletingLastPathComponent()
    }.appending(path: "specs/tla")

    /// scripts/test-packages.sh always passes the pinned checker, so the gate never skips the check
    /// and fails when that file cannot run. Only a plain `swift test` may go without one.
    private static var checker: String? {
        if let pinned = ProcessInfo.processInfo.environment["EVERYSTATE_BIN"], !pinned.isEmpty { return pinned }
        let homebrew = "/opt/homebrew/bin/everystate"
        return FileManager.default.isExecutableFile(atPath: homebrew) ? homebrew : nil
    }

    /// Tries every move in every place `system` can get to, and checks that the spec allows each step.
    /// Fails when the steps taken are not exactly `actions`. Returns how many places there are.
    @MainActor
    @discardableResult
    static func explore<System: SpecSystem>(
        _ system: System, against spec: String, actions: Set<String>
    ) async throws -> Int {
        var system = system
        var exploration = Exploration<AnyHashable, System.Move>()
        var lines = [TraceLine(action: nil, params: [], state: system.state)]
        // Far more than any class needs. A defect can open places without end, and the check of what
        // was recorded so far names its first wrong step.
        while lines.count < 15_000, let move = exploration.next(from: system.place, moves: system.moves) {
            let (start, before) = (system.place, system.state)
            let steps = try await system.make(move)
            let after = system.state
            if steps.isEmpty { try #require(before == after, "\(move) must change nothing") }
            lines += steps.map { TraceLine(action: $0.action, params: $0.params, state: $0.state) }
            if !steps.isEmpty { lines[lines.count - 1].state.merge(after) { $1 } }
            exploration.learn(move, from: start, to: system.place)
        }
        #expect(exploration.untried.isEmpty, "no known way leads there, or \(lines.count) steps were not enough")
        #expect(Set(lines.compactMap(\.action)) == actions)
        try await check(lines, against: spec)
        return exploration.placeCount
    }

    /// Fails unless the first line describes an initial state of the spec, and each later one a
    /// step the spec allows from there.
    static func check(
        _ lines: [TraceLine], against spec: String, isolation: isolated (any Actor)? = #isolation
    ) async throws {
        try #require(lines.count >= 2, "a trace needs the initial state and a step")
        guard let checker else { return }
        let trace = try Data(lines.map { try $0.json() }.joined(separator: Data("\n".utf8)))
        let (status, output) = try await conform(trace, to: spec, with: checker)
        let report = try JSONSerialization.jsonObject(with: output) as? [String: Any]
        let wrong = min(report?["line"] as? Int ?? 0, lines.count)
        let before = lines[max(0, wrong - 12)..<wrong].compactMap(\.action).joined(separator: ", ")
        #expect(
            status == 0 && report?["status"] as? String == "conforms"
                && report?["matched"] as? Int == lines.count && report?["ignored"] as? Int == 0,
            "\(spec), exit \(status), after \(before): \(String(decoding: output, as: UTF8.self))")
    }

    /// Off the main actor: the checker blocks a thread until it is done.
    @concurrent private static func conform(
        _ trace: Data, to spec: String, with checker: String
    ) async throws -> (Int32, Data) {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(spec)-\(UUID().uuidString).jsonl")
        try trace.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: checker)
        // The CONSTRAINT that bounds a check of the whole spec says nothing about a run.
        process.arguments = [
            "conform", "-json", "-noconstraints", "-trace", file.path, specs.appending(path: spec).path,
        ]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let report = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, report)
    }
}
