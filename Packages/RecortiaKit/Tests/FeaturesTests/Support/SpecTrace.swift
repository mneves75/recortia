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

/// A step of a spec, by its name there.
struct SpecStep {
    let action: String
    let params: [Any]

    init(_ action: String, _ params: Any...) {
        self.action = action
        self.params = params
    }
}

/// Swift code that a spec describes: the real object with its fakes, or a value that holds a state
/// machine and what its caller keeps beside it.
@MainActor
protocol SpecSystem {
    associatedtype Move: Hashable
    /// A fresh system, in an initial state of the spec.
    init()
    /// Every move to try in this state, also those that the code must refuse.
    var moves: [Move] { get }
    /// The spec's variables, as far as they show.
    var state: [String: AnyHashable] { get }
    /// All that the test can tell apart: the state, unless the system remembers more.
    var place: AnyHashable { get }
    /// Makes a move. Returns the steps it is in the spec, or none for a move that must change nothing.
    mutating func make(_ move: Move) async throws -> [SpecStep]
}

extension SpecSystem {
    var place: AnyHashable { state }
}

/// Checks recorded runs of the Swift code against specs/tla with `everystate conform`.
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

    /// Tries every move in every place the system can get to, and checks that the spec allows each
    /// step. It starts over when no known move leads back to a place with something left to try.
    /// Fails when `actions` are not exactly the steps the system took.
    @MainActor
    static func explore<System: SpecSystem>(
        _: System.Type, against spec: String, actions: Set<String>
    ) async throws {
        var exploration = Exploration<AnyHashable, System.Move>()
        var system = System()
        var lines = [TraceLine(action: nil, params: [], state: system.state)]
        var isFresh = true
        while true {
            let start = system.place
            guard let move = exploration.next(from: start, moves: system.moves) else {
                if exploration.untriedCount == 0 { break }
                try #require(!isFresh, "\(exploration.untriedCount) moves are in places that no known way leads to")
                system = System()
                lines.append(TraceLine(action: "StartOver", params: [], state: system.state))
                isFresh = true
                continue
            }
            isFresh = false
            let steps = try await system.make(move)
            let end = system.place
            if steps.isEmpty { try #require(start == end, "\(move) must change nothing") }
            lines += steps.map { TraceLine(action: $0.action, params: $0.params, state: [:]) }
            if !steps.isEmpty { lines[lines.count - 1].state = system.state }
            exploration.learn(move, from: start, to: end)
            try #require(lines.count < 100_000, "\(exploration.placeCount) places and still more to try")
        }
        #expect(Set(lines.compactMap(\.action)).subtracting(["StartOver"]) == actions)
        try await check(lines, against: spec)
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
        #expect(
            status == 0 && report?["status"] as? String == "conforms"
                && report?["matched"] as? Int == lines.count && report?["ignored"] as? Int == 0,
            "\(spec), exit \(status): \(String(decoding: output, as: UTF8.self))")
    }

    /// Off the main actor: the checker blocks a thread until it is done.
    @concurrent private static func conform(
        _ trace: Data, to spec: String, with checker: String
    ) async throws -> (Int32, Data) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "\(spec)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try trace.write(to: folder.appending(path: "trace.jsonl"))
        try FileManager.default.copyItem(
            at: specs.appending(path: "\(spec).tla"), to: folder.appending(path: "\(spec).tla"))
        // The same spec, in which a run can start over. Its properties are verify-tla.py's to check.
        let module = """
            ---- MODULE Runs ----
            EXTENDS \(spec)
            StartOver == Init'
            Runs == Init /\\ [][Next \\/ StartOver]_vars
            ====
            """
        try module.write(to: folder.appending(path: "Runs.tla"), atomically: false, encoding: .utf8)
        let constants = try String(contentsOf: specs.appending(path: "\(spec).cfg"), encoding: .utf8)
            .split(separator: "\n").filter { $0.hasPrefix("CONSTANT ") }
        try (["SPECIFICATION Runs"] + constants).joined(separator: "\n")
            .write(to: folder.appending(path: "Runs.cfg"), atomically: false, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: checker)
        process.arguments = ["conform", "-json", "-trace", "trace.jsonl", "Runs"]
        process.currentDirectoryURL = folder
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let report = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, report)
    }
}
