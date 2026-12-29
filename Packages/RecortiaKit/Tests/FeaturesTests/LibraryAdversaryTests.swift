import Domain
import Foundation
import MacPlatform
import Testing

@testable import Features

// The Library folder belongs to the person, who uses other apps on it as well: files appear, are replaced
// under the same name, or go away between two looks at the list. Whatever happens and in whatever order,
// an action touches only the files that the list showed, and Undo brings back exactly what went away.
// Every file here has contents of its own, so the folder itself says what happened to which file.
@Suite("The Library acts only on the files it showed", .serialized)
@MainActor
struct LibraryAdversaryTests {
    @Test("Only what was shown and chosen goes to the Trash, and Undo brings exactly that back", arguments: 0..<6)
    func whateverOthersDo(group: Int) throws {
        var counts: [String: Int] = [:]
        for seed in group * 20..<(group + 1) * 20 {
            var rng = SplitMix64(seed: UInt64(seed) &+ 0x11B)
            let shelf = try Shelf(using: &rng)
            defer { shelf.tearDown() }
            var done: [Shelf.Act] = []
            for _ in 0..<40 {
                let act = Shelf.Act.often.randomElement(using: &rng) ?? .look
                done.append(act)
                let broken = try shelf.perform(act, using: &rng)
                guard broken.isEmpty else {
                    Issue.record("seed \(seed), \(done.map(\.rawValue).joined(separator: " ")): \(broken)")
                    return
                }
            }
            counts.merge(shelf.counts, uniquingKeysWith: +)
        }
        // The rules say nothing when these never happen.
        for event in ["trashed", "partly", "brought back", "blocked", "kept its row"] {
            #expect(counts[event, default: 0] > 1, "\(event): \(counts)")
        }
    }
}

/// Two Library folders, what is in them, and one model that shows one of them.
@MainActor
private final class Shelf {
    enum Act: String, CaseIterable {
        case look, choose, chooseMore, search, chooseFolder, showAll
        case trash, cleanUp, bringBack, changeFolder
        // Another app.
        case adds, addsInFolder, replaces, rewrites, removes, tags

        /// The ones that matter together come more often.
        static let often =
            allCases + [.chooseMore, .chooseMore, .trash, .trash, .bringBack, .showAll, .showAll, .replaces, .adds]
    }

    private let home: URL
    private let folders: [URL]
    private var current = 0
    private let model = LibraryModel()
    /// What the list showed of each file, by its path in the folder.
    private var shown: [String: (id: UUID, contents: String)] = [:]
    /// What each Undo is to bring back.
    private var undo: [[String: String]] = []
    private var trashed: [URL: String] = [:]
    private var written = 0
    private(set) var counts: [String: Int] = [:]

    private var root: URL { folders[current] }

    /// Every run shares the one Trash, where another file of the same name could take this one's place.
    private let run = Int.random(in: 1_000_000..<10_000_000)
    private func path(_ name: String) -> String { "\(name) \(run).png" }

    init(using rng: inout SplitMix64) throws {
        home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        folders = ["One", "Two"].map { [home] in home.appending(path: $0, directoryHint: .isDirectory) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["a", "b", "Notes/a"] { try write(path(name), in: folder, using: &rng) }
        }
        model.reload(root: root)
        _ = look(known: false)
    }

    /// Removes what this test put into the Trash, and nothing that is there under the same name.
    func tearDown() {
        for (url, contents) in trashed where (try? String(contentsOf: url, encoding: .utf8)) == contents {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.removeItem(at: home)
    }

    func perform(_ act: Act, using rng: inout SplitMix64) throws -> [String] {
        let before = contents(of: root), other = contents(of: folders[1 - current])
        var broken: [String] = []
        switch act {
        case .look:
            model.reload(root: root)
            broken = look(known: true)
        case .choose: model.selection = Set([model.items.randomElement(using: &rng)?.id].compactMap { $0 })
        case .chooseMore:
            for item in model.items where Bool.random(using: &rng) { model.selection.insert(item.id) }
        case .search: model.searchQuery = ["a", "notes", "zzz"].randomElement(using: &rng) ?? ""
        case .chooseFolder: model.selectedFolder = ["", "Notes"].randomElement(using: &rng)
        case .showAll: (model.searchQuery, model.selectedFolder) = ("", nil)
        case .trash:
            let chosen = model.selectedItems
            broken = trash(chosen, before) { self.model.trashItems(chosen, in: self.root) }
        case .cleanUp:
            let cutoff = Date(timeIntervalSinceNow: -7 * 86_400)
            broken = trash(model.filteredItems.filter { $0.createdAt < cutoff }, before) {
                self.model.trashOlderThan(.sevenDays, in: self.root)
            }
        case .bringBack: broken = bringBack(before)
        case .changeFolder:
            noteTrashed()
            current = 1 - current
            undo = []
            model.reload(root: root)
            if model.canUndoTrash { broken.append("Undo of another folder is offered") }
            if !model.selection.isEmpty { broken.append("files of another folder are chosen") }
            broken += look(known: false)
            return broken
        case .adds:
            // Often under the name of a file that waits in the Trash.
            let gone = Bool.random(using: &rng) ? undo.last?.keys.sorted().first : nil
            try write(gone ?? path(Bool.random(using: &rng) ? "c" : "d"), in: root, using: &rng)
        case .addsInFolder: try write(path(Bool.random(using: &rng) ? "Notes/a" : "Notes/c"), in: root, using: &rng)
        case .replaces, .rewrites:
            guard let path = before.keys.sorted().randomElement(using: &rng) else { break }
            try write(path, in: root, atomically: act == .replaces, using: &rng)
        case .removes:
            guard let path = before.keys.sorted().randomElement(using: &rng) else { break }
            try FileManager.default.removeItem(at: root.appending(path: path))
        case .tags:
            guard let path = before.keys.sorted().randomElement(using: &rng) else { break }
            touched.insert(path)
            let mode = [0o600, 0o640, 0o644].randomElement(using: &rng) ?? 0o600
            try FileManager.default.setAttributes(
                [.posixPermissions: mode], ofItemAtPath: root.appending(path: path).path)
        }
        if contents(of: folders[1 - current]) != other { broken.append("the other folder changed") }
        return broken
    }

    /// The list is what is in the folder, the newest first. The row of a file that is still the same one
    /// stays the same row, chosen or not; another file is another row.
    private func look(known: Bool) -> [String] {
        var broken: [String] = []
        let files = contents(of: root)
        if Set(model.items.map(\.relativePath)) != Set(files.keys) { broken.append("the list is not the folder") }
        let dates = model.items.map(\.createdAt)
        if dates != dates.sorted(by: >) { broken.append("the newest are not first") }
        for item in model.items {
            guard known, let row = shown[item.relativePath] else { continue }
            if row.contents != files[item.relativePath], row.id == item.id {
                broken.append("\(item.relativePath) is another file in the same row")
            }
            if row.contents == files[item.relativePath], row.id != item.id, !touched.contains(item.relativePath) {
                broken.append("\(item.relativePath) is the same file in a new row")
            }
            if row.id == item.id { counts["kept its row", default: 0] += 1 }
        }
        shown = Dictionary(
            uniqueKeysWithValues: model.items.map { ($0.relativePath, ($0.id, files[$0.relativePath] ?? "")) })
        touched = []
        return broken
    }

    /// Files whose attributes another app changed: they may get a new row.
    private var touched: Set<String> = []

    private func trash(_ chosen: [LibraryItem], _ before: [String: String], _ action: () -> Void) -> [String] {
        let isSame = { (item: LibraryItem) in
            self.shown[item.relativePath].map { $0.id == item.id && $0.contents == before[item.relativePath] } ?? false
        }
        let expected = chosen.filter(isSame).map(\.relativePath)
        action()
        noteTrashed()
        var broken: [String] = []
        let after = contents(of: root)
        let left = before.filter { !expected.contains($0.key) }
        if after != left { broken.append("\(expected) had to go, and the folder is \(after) instead of \(left)") }
        if !expected.isEmpty {
            undo.append(before.filter { expected.contains($0.key) })
            counts[expected.count < chosen.count ? "partly" : "trashed", default: 0] += 1
        }
        if !chosen.isEmpty, (model.lastError == nil) != (expected.count == chosen.count) {
            broken.append(
                "\(expected.count) of \(chosen.count) went, and it says \(String(describing: model.lastError))")
        }
        if model.canUndoTrash != !undo.isEmpty { broken.append("Undo is offered: \(model.canUndoTrash)") }
        return broken + (chosen.isEmpty ? [] : look(known: true))
    }

    private func bringBack(_ before: [String: String]) -> [String] {
        model.undoLastTrash(in: root)
        guard let batch = undo.popLast() else { return contents(of: root) == before ? [] : ["Undo without a Trash"] }
        let blocked = batch.filter { before[$0.key] != nil }
        if !blocked.isEmpty { undo.append(blocked) }
        counts[blocked.isEmpty ? "brought back" : "blocked", default: 0] += 1
        var broken: [String] = []
        let expected = before.merging(batch) { old, _ in old }
        if contents(of: root) != expected {
            broken.append("\(batch) had to come back, and \(contents(of: root)) is there")
        }
        if model.canUndoTrash != !undo.isEmpty { broken.append("Undo is offered: \(model.canUndoTrash)") }
        if (model.lastError == .restoreNameTaken) != !blocked.isEmpty {
            broken.append("\(blocked.count) could not come back, and it says \(String(describing: model.lastError))")
        }
        return broken + look(known: true)
    }

    private func noteTrashed() {
        for record in model.undoStack.joined() {
            trashed[record.trashedURL] = try? String(contentsOf: record.trashedURL, encoding: .utf8)
        }
    }

    // MARK: Files

    private func write(_ path: String, in folder: URL, atomically: Bool = true, using rng: inout SplitMix64) throws {
        let url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        written += 1
        // All contents have the same length, so only the file or its date can tell two of them apart.
        let contents = home.lastPathComponent + String(format: " %06d", written)
        try Data(contents.utf8).write(to: url, options: atomically ? .atomic : [])
        let age = Double(Int.random(in: 0..<20, using: &rng)) * 86_400 + Double(written)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
    }

    private func contents(of folder: URL) -> [String: String] {
        var files: [String: String] = [:]
        for prefix in ["", "Notes/"] {
            let names =
                (try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: prefix).path)) ?? []
            for name in names where name.hasSuffix(".png") {
                files[prefix + name] = try? String(contentsOf: folder.appending(path: prefix + name), encoding: .utf8)
            }
        }
        return files
    }
}
