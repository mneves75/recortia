import Domain
import Foundation
import RecortiaFixtures
import Testing
import os

@testable import MacPlatform

/// Saves in a random place: any kind of volume, any spelling of the folder, any name, whatever is already
/// there, and a disk that writes a little at a time, not at all, or fails (FR-07, EXP-02).
///
/// A save with nothing in its way succeeds and leaves one whole file more. Any other save says which of the
/// things in its way it was, and leaves nothing. `FileSinkAdversaryTests` adds another program that acts
/// during the save.
@Suite("A save in any place works, or says what is in its way")
struct SaveConditionsTests {
    @Test("Every save works or gives the true reason", arguments: 0..<8)
    func anyPlace(volume: Int) throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(root) }
        let traits = VolumeTraits(
            exclusiveRename: volume & 1 != 0, swap: volume & 2 != 0, enforcesOwners: volume & 4 != 0)
        var random = SeededGenerator(seed: UInt64(volume))
        var seen: [String: Int] = [:]
        for number in 0..<150 {
            let place = try Place(in: root.appending(path: "\(number)"), traits: traits, using: &random)
            seen[place.save(), default: 0] += 1
            for problem in place.problems { Issue.record("\(place): \(problem)") }
        }
        // Control: every obstacle was met, and most of the time there was none.
        #expect(seen["saved", default: 0] > 40, "\(seen)")
        #expect(seen["\(SinkError.nameTooLong)"] != nil && seen["\(SinkError.destinationExists)"] != nil, "\(seen)")
        #expect(seen["\(SinkError.diskFull)"] != nil || seen["leftover"] != nil, "\(seen)")
    }

    @Test("A Library copy is one whole file more, or leaves the Library as it was")
    func libraryCopies() async throws {
        let home = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(home) }
        var random = SeededGenerator(seed: 0x11B)
        var seen: [String: Int] = [:]
        for number in 0..<200 {
            let root = home.appending(path: "\(number)", directoryHint: .isDirectory)
            let apps = [nil, "", "Safari", "../Safari", ".hidden", "a/b", "漢字", String(repeating: "x", count: 300)]
            let app = apps.randomElement(using: &random) ?? nil
            let ending =
                ["", "", "revoked", "canceled", "file in the way", "link in the way", "no folder"]
                .randomElement(using: &random) ?? ""
            if ending != "no folder" {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            }
            if ending.hasSuffix("in the way") {
                let place = root.appending(path: LibraryFolderNameSanitizer.sanitize(app) ?? "Other")
                if ending.hasPrefix("file") {
                    try Data("old".utf8).write(to: place)
                } else {
                    try FileManager.default.createSymbolicLink(at: place, withDestinationURL: home)
                }
            }
            let lease = ExportLease()
            if ending == "revoked" { lease.revoke() }
            let organizes = Bool.random(using: &random)
            let before = Self.tree(root)
            let copy = Task { [snapshot = TestSupport.snapshot(suggestedFilename: "s.png")] in
                if ending == "canceled" { withUnsafeCurrentTask { unsafe $0?.cancel() } }
                return try LibraryStore().save(
                    snapshot, in: root, appName: app, organizeByApp: organizes, lease: lease)
            }
            var after = Self.tree(root)
            let name = "\(ending), \(app ?? "no app"), \(organizes ? "in its folder" : "in one folder")"
            switch await copy.result {
            case .success(let item):
                after = Self.tree(root)
                seen["saved", default: 0] += 1
                #expect(["", "file in the way", "link in the way"].contains(ending), "\(name): saved")
                #expect(after[item.relativePath] == TestSupport.snapshot().bytes, "\(name): \(after.keys)")
                after[item.relativePath] = nil
                if let folder = item.folderName, before[folder] == nil { after[folder] = nil }
            case .failure:
                after = Self.tree(root)
                seen[ending, default: 0] += 1
            }
            #expect(after == before, "\(name): \(before.keys) became \(after.keys)")
        }
        #expect(seen.count == 6 && seen[""] == nil, "\(seen)")
    }

    /// Everything under `root` by its path; a folder has no contents.
    private static func tree(_ root: URL) -> [String: Data] {
        var tree: [String: Data] = [:]
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? [] {
            tree[path] = FileManager.default.contents(atPath: root.appending(path: path).path) ?? Data()
        }
        return tree
    }
}

private final class Place: CustomStringConvertible {
    enum Save: CaseIterable { case new, overwrite, unique }
    enum Existing: CaseIterable { case nothing, file, numberedFiles, folder, link }
    enum Spelling: CaseIterable { case plain, otherCase, otherUnicodeForm, throughLink, withDots }
    enum Disk: CaseIterable { case fast, slow, interrupted, stuck, full, refusing }

    private let folder: URL
    private let spelled: URL
    private let traits: VolumeTraits
    private let kind: Save
    private let existing: Existing
    private let spelling: Spelling
    private let disk: Disk
    private let name: String
    private let limit: Int
    private let seed: UInt64
    private let snapshot: ShareSnapshot
    private(set) var problems: [String] = []

    var description: String {
        """
        \(traits.exclusiveRename ? "exclusive rename, " : "")\(traits.swap ? "swap, " : "")\
        \(traits.enforcesOwners ? "owners, " : "")\(kind), \(existing), \(spelling), \(disk) disk, \
        a name of \(name.utf8.count) of \(limit) bytes
        """
    }

    init(in home: URL, traits: VolumeTraits, using random: inout SeededGenerator) throws {
        // Most places have one obstacle or none, so that no obstacle hides behind another.
        func often<Value>(_ usual: Value, _ all: [Value]) -> Value {
            Int.random(in: 0..<3, using: &random) == 0 ? all.randomElement(using: &random) ?? usual : usual
        }
        self.traits = traits
        kind = Save.allCases.randomElement(using: &random) ?? .new
        existing = often(.nothing, Existing.allCases)
        spelling = Spelling.allCases.randomElement(using: &random) ?? .plain
        disk = often(.fast, Disk.allCases)
        limit = often(255, [24, 60, 143])
        let letters = ["a", "Z", "é", "e\u{301}", "漢", "👩‍👩‍👧", " ", "(2)", "."]
        var name = "s"
        for _ in 0..<often(6, [0, 18, 40, 140, 230]) { name += letters.randomElement(using: &random) ?? "" }
        self.name =
            name
            + often("x.png", ["x.png", "." + String(repeating: "y", count: Int.random(in: 190...260, using: &random))])
        seed = random.next()
        snapshot = TestSupport.snapshot(suggestedFilename: self.name)
        folder = home.appending(path: "Pictures é", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = home.appending(path: "Link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        spelled =
            switch spelling {
            case .plain: folder
            case .otherCase: home.appending(path: "PICTURES É", directoryHint: .isDirectory)
            case .otherUnicodeForm: home.appending(path: "Pictures e\u{301}", directoryHint: .isDirectory)
            case .throughLink: link
            case .withDots: home.appending(path: "Link/../Pictures é/.", directoryHint: .isDirectory)
            }
        // A save that a crash ended leaves its folder, which can hold the only copy.
        if often(false, [true]) {
            let left = folder.appending(path: ".recortia-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: left, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data("only copy".utf8).write(to: left.appending(path: "capture"))
        }
        // A name that no file can have has nothing under it either.
        guard isPossible else { return }
        let url = folder.appending(path: target)
        switch existing {
        case .nothing: break
        case .file: try Data("old".utf8).write(to: url)
        case .numberedFiles:
            for attempt in 1...3 {
                let numbered = ExportFilename.deduplicated(target, attempt: attempt)
                guard numbered.utf8.count <= 255 else { break }
                try Data("old".utf8).write(to: folder.appending(path: numbered))
            }
        case .folder: try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        case .link:
            let victim = home.appending(path: "victim")
            try Data("old".utf8).write(to: victim)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: victim)
        }
    }

    /// The first name the save tries. A URL writes "é" as two characters, which takes a byte more.
    private var target: String {
        kind == .unique
            ? SafeFilename.sanitize(name, fallbackExtension: "png") : folder.appending(path: name).lastPathComponent
    }
    private var isPossible: Bool { target.utf8.count <= 255 }

    /// Everything in the way of this save. The save names one of them.
    private var obstacles: [SinkError] {
        var obstacles: [SinkError] = []
        // " (4)" at most, behind the files that are there.
        let longest = kind == .unique && existing != .nothing ? target.utf8.count + 4 : target.utf8.count
        if longest > limit { obstacles.append(.nameTooLong) }
        if isPossible {
            switch (kind, existing) {
            case (.new, .nothing), (.unique, _), (.overwrite, .nothing), (.overwrite, .file),
                (.overwrite, .numberedFiles):
                break
            case (.new, _): obstacles.append(.destinationExists)
            case (.overwrite, _): obstacles.append(.accessDenied)
            }
        }
        switch disk {
        case .fast, .slow, .interrupted: break
        case .stuck: obstacles.append(.writeFailed(code: Int(EIO)))
        case .full: obstacles.append(.diskFull)
        case .refusing: obstacles.append(.accessDenied)
        }
        return obstacles
    }

    /// Without private folders or exclusive renames a new file is written under its name at once (decisions.md).
    private var writesInPlace: Bool { !traits.exclusiveRename || !traits.enforcesOwners }

    /// Whether something is in the way for certain. A name with a number can still fit.
    private var mustFail: Bool {
        obstacles.contains { $0 != .nameTooLong } || target.utf8.count > limit
    }

    func save() -> String {
        var system = POSIXFileSystem()
        system.volumeTraits = { [traits] _ in traits }
        system.nameLimit = { [limit] _ in limit }
        unsafe system.writeBytes = Self.writer(disk, seed: seed)
        let sink = FileSink(fileSystem: system)
        let before = entries
        // The app chooses this name, so nobody can shorten it.
        if kind == .unique, !isPossible || target.hasPrefix(".") { problems.append("chose the name \(target)") }
        do throws(SinkError) {
            let url =
                try kind == .unique
                ? sink.saveUnique(snapshot, in: spelled)
                : sink.save(snapshot, to: spelled.appending(path: name), overwrite: kind == .overwrite)
            if mustFail { problems.append("succeeded in spite of \(obstacles)") }
            let saved = url.lastPathComponent
            if FileManager.default.contents(atPath: url.path) != snapshot.bytes {
                problems.append("the returned file \(saved) is not what was saved")
            }
            var after = entries
            if after.removeValue(forKey: Self.form(saved)) != snapshot.bytes {
                problems.append("\(saved) is not in the folder: \(entries.keys)")
            }
            var others = before
            if let old = others.removeValue(forKey: Self.form(saved)), kind != .overwrite {
                problems.append("replaced \(saved), which held \(old.count) bytes")
            }
            if after != others { problems.append("changed something else: \(before.keys) became \(entries.keys)") }
            return "saved"
        } catch {
            if case .leftover(let name) = error, writesInPlace, !obstacles.isEmpty {
                // What was claimed by its name is never removed by its name: the person hears where it is.
                var others = entries
                if others.removeValue(forKey: Self.form(String(name.prefix { $0 != "/" }))) == nil || others != before {
                    problems.append("named \(name) as all that was left of \(entries.keys)")
                }
                return "leftover"
            }
            if obstacles.isEmpty {
                problems.append("failed with \(error), but nothing is in the way")
            } else if !obstacles.contains(error) {
                problems.append("said \(error), but \(obstacles) is in the way")
            }
            if entries != before { problems.append("failed with \(error) and left \(entries.keys)") }
            return "\(error)"
        }
    }

    private static func writer(_ disk: Disk, seed: UInt64) -> @Sendable (Int32, UnsafeRawPointer, Int) -> Int {
        let calls = Counter(seed: seed)
        return { descriptor, bytes, count in
            let number = calls.next()
            switch disk {
            case .fast: return unsafe Darwin.write(descriptor, bytes, count)
            case .slow: return unsafe Darwin.write(descriptor, bytes, min(count, 1 + number % 7))
            case .interrupted:
                guard number % 3 != 0 else {
                    errno = EINTR
                    return -1
                }
                return unsafe Darwin.write(descriptor, bytes, min(count, 5))
            case .stuck, .full, .refusing:
                if number % 4 < 2, number < 4 { return unsafe Darwin.write(descriptor, bytes, min(count, 2)) }
                guard disk != .stuck else {
                    guard number > 100_000 else { return 0 }
                    Issue.record("a write that makes no progress is repeated forever")
                    errno = EDOM
                    return -1
                }
                errno = disk == .full ? ENOSPC : EACCES
                return -1
            }
        }
    }

    /// The folder's files by name, and what else is there.
    private var entries: [String: Data] {
        var entries: [String: Data] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            var status = stat()
            let isFile = lstat(folder.path + "/" + name, &status) == 0 && status.st_mode & S_IFMT == S_IFREG
            let contents = isFile ? FileManager.default.contents(atPath: folder.path + "/" + name) : nil
            let inside = try? FileManager.default.contentsOfDirectory(atPath: folder.path + "/" + name)
            entries[Self.form(name)] = contents ?? Data("no file: \(inside ?? [])".utf8)
        }
        return entries
    }

    private static func form(_ name: String) -> String { name.precomposedStringWithCanonicalMapping }
}

/// Counts the writes of one save, which come from one thread at a time.
private final class Counter: Sendable {
    private let count: OSAllocatedUnfairLock<Int>
    init(seed: UInt64) { count = OSAllocatedUnfairLock(initialState: Int(seed % 4)) }
    func next() -> Int {
        count.withLock {
            $0 += 1
            return $0
        }
    }
}
