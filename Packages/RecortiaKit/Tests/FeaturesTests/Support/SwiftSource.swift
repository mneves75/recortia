import Foundation

/// Finds declarations in Swift source text, for tests that compare what the code declares with what
/// the tests cover. It reads plain declarations, not every way Swift allows to write one.
enum SwiftSource {
    struct Function: Hashable {
        let name: String
        let isPublic: Bool
        let isAsync: Bool
    }

    private static let repository = (0..<6).reduce(URL(filePath: #filePath)) { url, _ in
        url.deletingLastPathComponent()
    }

    static func file(_ path: String) -> URL { repository.appending(path: path) }

    /// Every Swift file under `folder` of the repository, without comments, by its path from there.
    static func files(in folder: String) throws -> [String: String] {
        let root = repository.appending(path: folder, directoryHint: .isDirectory)
        guard let paths = FileManager.default.enumerator(atPath: root.path) else { return [:] }
        var files: [String: String] = [:]
        for case let path as String in paths where path.hasSuffix(".swift") {
            files[path] = withoutComments(try String(contentsOf: root.appending(path: path), encoding: .utf8))
        }
        return files
    }

    static func withoutComments(_ source: String) -> String {
        source.replacing(/(^|\s)\/\/[^\n]*/.anchorsMatchLineEndings()) { String($0.output.1) }
    }

    static func functions(in source: String) -> [Function] {
        source.matches(of: /((?:[\w@]+(?:\(\w+\))?\s+)*)func\s+(\w+)/).map { match in
            Function(
                name: String(match.output.2), isPublic: match.output.1.contains("public"),
                isAsync: effects(of: source[match.range.upperBound...]).contains(/\basync\b/))
        }
    }

    /// The variables and constants that keep a task, declared with their type.
    static func storedTasks(in source: String) -> [String] {
        source.matches(of: /\b(?:var|let)\s+(\w+)\s*:[^=\n{(]*\bTask</).map { String($0.output.1) }
    }

    /// What stands between the parameters of a function and its body or the next declaration.
    private static func effects(of rest: Substring) -> Substring {
        var depth = 0
        guard
            let end = rest.firstIndex(where: { character in
                if character == "(" { depth += 1 }
                if character == ")" { depth -= 1 }
                return character == ")" && depth == 0
            })
        else { return "" }
        let tail = rest[end...]
        return tail.firstMatch(of: /\{|\bfunc\b|\bvar\b|\n\s*\n|\n\s*\}/).map { tail[..<$0.range.lowerBound] } ?? tail
    }
}
