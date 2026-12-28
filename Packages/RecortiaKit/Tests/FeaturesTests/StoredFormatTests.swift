import Domain
import Foundation
import Testing

@testable import Features

/// What a version stores, every other version must read: an update reads the settings of the version
/// before it, and going back must not lose them (PREF-01).
///
/// `docs/specs/stored-format.txt` records the format. The tests derive the format of this code from the
/// stored types themselves and compare the two, so a renamed property, a new required key or a new stored
/// value fails here, and nobody has to remember an old file to test with.
@Suite("Stored settings and documents stay readable by older and newer versions")
struct StoredFormatTests {
    /// In how many of the objects around it a value is written.
    enum Amount: String { case always, sometimes, never }

    /// One stored value: how this code reads it, and what this code writes.
    struct Entry: Equatable, CustomStringConvertible {
        var path: String
        var kind: String
        var isRequired: Bool
        var written: Amount
        var names: [String]

        var description: String {
            ([path, kind, isRequired ? "required" : "optional", written.rawValue] + names)
                .joined(separator: " ")
        }

        init(path: String, kind: String, isRequired: Bool, written: Amount, names: [String]) {
            (self.path, self.kind, self.isRequired) = (path, kind, isRequired)
            (self.written, self.names) = (written, names)
        }

        init?(line: Substring) {
            let words = line.split(separator: " ").map(String.init)
            guard words.count >= 4, let written = Amount(rawValue: words[3]) else { return nil }
            self.init(
                path: words[0], kind: words[1], isRequired: words[2] == "required", written: written,
                names: Array(words[4...]))
        }
    }

    private static let samples = 3_000

    @Test("The settings keep the recorded format, for the versions before and after this one")
    @MainActor
    func settingsKeepTheirFormat() throws {
        let decoder = try RandomDecoder(seed: 0x5E77, typesIn: "Packages/RecortiaKit/Sources/Domain")
        var written = Written()
        for _ in 0..<Self.samples {
            let storage = MemoryPreferenceStorage()
            let store = SettingsStore(storage: storage)
            let drawn = try decoder.next(Preferences.self)
            store.update { $0 = drawn }
            guard let data = storage.preferenceData(forKey: SettingsStore.storageKey) else { continue }
            let again = SettingsStore(storage: storage)
            let lost = zip(
                Mirror(reflecting: store.preferences).children, Mirror(reflecting: again.preferences).children
            )
            .filter { "\($0.0.value)" != "\($0.1.value)" }
            .map { "\($0.0.label ?? ""): \($0.0.value) came back as \($0.1.value)" }
            #expect(again.loadIssue == nil && lost.isEmpty && again.preferences == store.preferences, "\(lost)")
            try written.add(data)
        }
        try compare("settings", decoder.reads, written, olderVersionsReadIt: true)
    }

    @Test("Documents keep the recorded format, for the versions after this one")
    func documentsKeepTheirFormat() throws {
        let decoder = try RandomDecoder(seed: 0xD0C5, typesIn: "Packages/RecortiaKit/Sources/Domain")
        var written = Written()
        for _ in 0..<Self.samples {
            let document = try decoder.next(Document.self)
            let data = try JSONEncoder().encode(document)
            #expect(try JSONDecoder().decode(Document.self, from: data) == document)
            try written.add(data)
        }
        try compare("document", decoder.reads, written, olderVersionsReadIt: false)
    }

    @Test("A file without a key that came later is read, and keeps its bytes when it is stored again")
    func olderFilesKeepTheirBytes() throws {
        let decoder = try RandomDecoder(seed: 0x01D, typesIn: "Packages/RecortiaKit/Sources/Domain")
        var random = SplitMix64(seed: 0x01D)
        var removed: Set<String> = []
        func check<Value: Codable>(_ type: Value.Type) throws {
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoder.next(type)))
            let optional = { (path: String) in decoder.reads[path]?.isRequired == false }
            guard let path = Self.remove(from: &object, at: "", where: optional, using: &random) else { return }
            removed.insert("\(type).\(path)")
            let older = try JSONSerialization.data(withJSONObject: object)
            let again = try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(JSONDecoder().decode(type, from: older)))
            #expect(
                (again as? NSObject) == (object as? NSObject),
                "\(type) without \(path) is stored with it, or with other values")
        }
        for _ in 0..<Self.samples {
            try check(Preferences.self)
            try check(Document.self)
        }
        #expect(removed.count > 50, "only these were left out: \(removed.sorted())")
    }

    // MARK: Comparison with the record

    private func compare(
        _ root: String, _ reads: [String: RandomDecoder.Read], _ written: Written, olderVersionsReadIt: Bool
    ) throws {
        let entries = reads.filter { !$0.key.isEmpty }.map { path, read in
            Entry(
                path: "\(root).\(path)", kind: read.kind, isRequired: read.isRequired,
                written: written.amount(at: path),
                names: (olderVersionsReadIt ? written.names(at: path, kind: read.kind) : read.names).sorted())
        }
        let recorded = try Dictionary(
            uniqueKeysWithValues: String(contentsOf: SwiftSource.file("docs/specs/stored-format.txt"), encoding: .utf8)
                .split(separator: "\n").filter { $0.hasPrefix("\(root).") }.compactMap(Entry.init(line:))
                .map { ($0.path, $0) })
        var unrecorded: [Entry] = []
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            guard let old = recorded[entry.path] else {
                let around = entry.path.split(separator: ".").dropLast().joined(separator: ".")
                let isNewGroup = around != root && recorded[around] == nil && recorded[around + "[]"] == nil
                unrecorded.append(entry)
                #expect(
                    !entry.isRequired || isNewGroup,
                    "Nothing stored before has \(entry.path), and reading requires it: make it optional.")
                continue
            }
            #expect(old.kind == entry.kind, "\(entry.path) was stored as \(old.kind) and is read as \(entry.kind)")
            #expect(old.isRequired || !entry.isRequired, "\(entry.path) is required, but older files can lack it")
            let gone = Set(old.names).subtracting(entry.names), new = Set(entry.names).subtracting(old.names)
            #expect(gone.isEmpty, "\(entry.path) no longer knows \(gone.sorted()), which older files contain")
            let count = written.count(at: String(entry.path.dropFirst(root.count + 1)))
            #expect(
                old.written == .never || count >= 5 * max(2, old.names.count),
                "\(entry.path) is in only \(count) samples: it is no longer stored, or RandomDecoder rarely draws a valid one"
            )
            guard olderVersionsReadIt else {
                #expect(new.isEmpty, "\(entry.path) can now be \(new.sorted()): record it as\n\(entry)")
                continue
            }
            #expect(
                new.isEmpty,
                "Older versions cannot read \(new.sorted()) in \(entry.path) and would lose every setting: use a new optional key"
            )
            #expect(
                old.written != .always || entry.written == .always,
                "\(entry.path) is not always stored, but older versions need it to read any setting")
        }
        #expect(
            unrecorded.isEmpty,
            """
            New stored values. Add these lines to docs/specs/stored-format.txt:
            \(unrecorded.map(\.description).joined(separator: "\n"))
            """)
        let missing = Set(recorded.keys).subtracting(entries.map(\.path)).sorted()
        #expect(missing.isEmpty, "no longer read, but stored by older versions: \(missing)")
    }

    /// Which values the encoded samples contain.
    private struct Written {
        private var counts: [String: Int] = [:]
        private var texts: [String: Set<String>] = [:]
        private var keys: [String: Set<String>] = [:]

        mutating func add(_ data: Data) throws { count(try JSONSerialization.jsonObject(with: data), at: "") }

        private mutating func count(_ value: Any, at path: String) {
            counts[path, default: 0] += 1
            if let object = value as? [String: Any] {
                keys[path, default: []].formUnion(object.keys)
                for (key, child) in object { count(child, at: path.isEmpty ? key : "\(path).\(key)") }
            } else if let list = value as? [Any] {
                for item in list { count(item, at: path + "[]") }
            } else if let text = value as? String {
                texts[path, default: []].insert(text)
            }
        }

        func count(at path: String) -> Int { counts[path] ?? 0 }

        func amount(at path: String) -> Amount {
            guard let count = counts[path] else { return .never }
            let around = path.split(separator: ".").dropLast().joined(separator: ".")
            return path.hasSuffix("[]") || count == counts[around] ? .always : .sometimes
        }

        func names(at path: String, kind: String) -> Set<String> {
            switch kind {
            case "choice": texts[path] ?? []
            case "case": keys[path] ?? []
            default: []
            }
        }
    }

    /// Removes one value that may be missing, and returns its path.
    private static func remove(
        from value: inout Any, at path: String, where isOptional: (String) -> Bool, using random: inout SplitMix64
    ) -> String? {
        if var object = value as? [String: Any] {
            for key in object.keys.sorted().shuffled(using: &random) {
                let child = path.isEmpty ? key : "\(path).\(key)"
                if Bool.random(using: &random), var inner = object[key],
                    let removed = remove(from: &inner, at: child, where: isOptional, using: &random)
                {
                    object[key] = inner
                    value = object
                    return removed
                }
                if isOptional(child) {
                    object[key] = nil
                    value = object
                    return child
                }
            }
        } else if var list = value as? [Any], let index = list.indices.randomElement(using: &random) {
            guard let removed = remove(from: &list[index], at: path + "[]", where: isOptional, using: &random) else {
                return nil
            }
            value = list
            return removed
        }
        return nil
    }
}
