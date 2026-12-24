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
    private static func conform(_ trace: Data, to spec: String, with checker: String) async throws -> (Int32, Data) {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(spec)-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try trace.write(to: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: checker)
        process.arguments = [
            "conform", "-json", "-trace", file.path(percentEncoded: false),
            specs.appending(path: spec).path(percentEncoded: false),
        ]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let report = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, report)
    }
}
