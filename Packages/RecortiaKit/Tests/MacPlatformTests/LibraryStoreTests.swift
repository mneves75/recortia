import Domain
import Foundation
import MacPlatform
import Testing

@Suite("Opt-in sanitized local library store (ADR-015)")
struct LibraryStoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-lib-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSnapshot(name: String = "Recortia-2026-12-02-164500.png") -> ShareSnapshot {
        // Minimal valid 1x1 PNG bytes for ShareSnapshot test via FileSink.
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x00])
        return ShareSnapshot(
            documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
            pixelSize: PixelSize(width: 1, height: 1), bytes: pngHeader, filename: ExportName(literal: name))
    }

    @Test("Save, scan, Trash, and Undo restore round-trip inside user folder")
    func saveScanTrashAndUndo() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LibraryStore(trasher: fakeTrash(in: root))
        let saved = try store.save(makeSnapshot(), in: root, appName: "Safari", organizeByApp: true)
        #expect(saved.folderName == "Safari")
        #expect(saved.relativePath.hasPrefix("Safari/"))

        let scanned = try store.scan(root: root)
        #expect(scanned.count == 1)
        #expect(scanned.first?.relativePath == saved.relativePath)

        let undoRecords = try store.trash(scanned, in: root)
        #expect(undoRecords.count == 1)
        #expect(try store.scan(root: root).isEmpty)

        let restoredCount = try store.restore(undoRecords, in: root)
        #expect(restoredCount == 1)
        let afterRestore = try store.scan(root: root)
        #expect(afterRestore.count == 1)
        #expect(afterRestore.first?.relativePath == saved.relativePath)
    }

    @Test("Scan ignores dotfiles and symlinks; trash refuses path traversal")
    func symlinkAndTraversalDefense() throws {
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let secretOutside = outside.appendingPathComponent("secret.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: secretOutside)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appendingPathComponent(".hidden.png"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link.png"), withDestinationURL: secretOutside)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("LinkedFolder"), withDestinationURL: outside)

        let store = LibraryStore()
        let items = try store.scan(root: root)
        #expect(items.isEmpty)

        let hostileItem = LibraryItem(
            relativePath: "../secret.png", filename: "secret.png", folderName: nil, createdAt: Date(), byteCount: 4)
        #expect(throws: LibraryStoreError.unsafePath) {
            _ = try store.trash([hostileItem], in: root)
        }
        #expect(FileManager.default.fileExists(atPath: secretOutside.path))
    }

    /// A Trash stand-in inside the test folder, so no test file reaches the person's Trash.
    private func fakeTrash(in dir: URL) -> LibraryStore.Trasher {
        { url in
            let bin = dir.appendingPathComponent(".FakeTrash-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
    }

    @Test("Move files into a folder and back with Undo, never overwriting an existing file")
    func moveAndUndoNeverOverwrite() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore()
        let first = try store.save(makeSnapshot(name: "Shot.png"), in: root, appName: nil, organizeByApp: false)
        let folder = try store.createFolder(named: "Design", in: root)
        #expect(folder == "Design")
        // A different file already holds the name in the destination.
        let occupant = root.appendingPathComponent("Design/Shot.png")
        try Data("occupant".utf8).write(to: occupant)

        let records = try store.move([first], toFolder: "Design", in: root)
        #expect(records.count == 1)
        let moved = try #require(records.first)
        #expect(moved.fromRelativePath == "Shot.png")
        #expect(moved.toRelativePath.hasPrefix("Design/"), "landed in the folder")
        #expect(moved.toRelativePath != "Design/Shot.png", "took a free name instead of replacing")
        #expect(try Data(contentsOf: occupant) == Data("occupant".utf8), "the occupant is untouched")

        // Someone recreated the original name meanwhile: Undo keeps it and restores beside it.
        try Data("new".utf8).write(to: root.appendingPathComponent("Shot.png"))
        let restored = try store.undoMoves(records, in: root)
        #expect(restored == 0, "Undo never replaces a file that took the old name")
        #expect(try Data(contentsOf: root.appendingPathComponent("Shot.png")) == Data("new".utf8))
        try FileManager.default.removeItem(at: root.appendingPathComponent("Shot.png"))
        #expect(try store.undoMoves(records, in: root) == 1)
        #expect(try store.scan(root: root).contains { $0.relativePath == "Shot.png" })
    }

    @Test("Moves refuse traversal, hidden and symlinked folders")
    func moveRefusesHostileDestinations() throws {
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let store = LibraryStore()
        let item = try store.save(makeSnapshot(name: "A.png"), in: root, appName: nil, organizeByApp: false)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Linked"), withDestinationURL: outside)
        for hostile in ["..", "../x", "a/b", ".hidden", "Linked", ""] {
            #expect(throws: LibraryStoreError.self, "\(hostile) is refused") {
                _ = try store.move([item], toFolder: hostile, in: root)
            }
        }
        #expect(throws: LibraryStoreError.self) { _ = try store.createFolder(named: "..", in: root) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("A.png").path))
    }

    @Test("Organize Now files unfiled captures by their recorded app, and Undo puts them back")
    func organizeFromIndexAndUndo() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(trasher: fakeTrash(in: root))
        // A plain file holds the Safari folder's name, so the capture lands unfiled with its app noted.
        let blocker = root.appendingPathComponent("Safari")
        try Data("x".utf8).write(to: blocker)
        let safari = try store.save(makeSnapshot(name: "S.png"), in: root, appName: "Safari", organizeByApp: true)
        let unknown = try store.save(makeSnapshot(name: "U.png"), in: root, appName: nil, organizeByApp: true)
        let optedOut = try store.save(makeSnapshot(name: "O.png"), in: root, appName: "Mail", organizeByApp: false)
        #expect(safari.folderName == nil && unknown.folderName == nil && optedOut.folderName == nil)
        #expect(
            store.readIndex(in: root).sourceApps == ["S.png": "Safari"],
            "no app name is stored without the person's Organize-by-app consent")
        try FileManager.default.removeItem(at: blocker)

        let plan = store.readIndex(in: root).organizePlan(for: try store.scan(root: root))
        #expect(plan.map(\.item.filename) == ["S.png"], "only captures with a recorded app are planned")
        #expect(plan.first?.folderName == "Safari")

        let records = try store.organize(plan, in: root)
        #expect(try store.scan(root: root).map(\.relativePath).sorted() == ["O.png", "Safari/S.png", "U.png"])
        #expect(try store.undoMoves(records, in: root) == 1)
        #expect(try store.scan(root: root).map(\.relativePath).sorted() == ["O.png", "S.png", "U.png"])
        #expect(
            store.readIndex(in: root).organizePlan(for: try store.scan(root: root)).count == 1,
            "after Undo the capture can be organized again")
    }

    @Test("A hostile index is ignored: symlinked, oversized, traversal names and unsanitized apps")
    func hostileIndexIsIgnored() throws {
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let store = LibraryStore()
        _ = try store.save(makeSnapshot(name: "A.png"), in: root, appName: nil, organizeByApp: false)
        let indexURL = root.appendingPathComponent(LibraryIndex.fileName)

        let hostile = #"{"version":1,"sourceApps":{"A.png":"../Escape","../B.png":"Safari","C.txt":"Mail"}}"#
        try Data(hostile.utf8).write(to: indexURL)
        #expect(store.readIndex(in: root).sourceApps.isEmpty, "unsanitized apps and names are dropped")

        try FileManager.default.removeItem(at: indexURL)
        let planted = outside.appendingPathComponent("index.json")
        try Data(#"{"version":1,"sourceApps":{"A.png":"Safari"}}"#.utf8).write(to: planted)
        try FileManager.default.createSymbolicLink(at: indexURL, withDestinationURL: planted)
        #expect(store.readIndex(in: root).sourceApps.isEmpty, "a symlinked index is never followed")

        try FileManager.default.removeItem(at: indexURL)
        var big = Data(#"{"version":1,"sourceApps":{"A.png":"Safari"},"pad":""#.utf8)
        big.append(Data(repeating: 0x61, count: LibraryIndex.maxBytes))
        big.append(Data(#""}"#.utf8))
        try big.write(to: indexURL)
        #expect(store.readIndex(in: root).sourceApps.isEmpty, "an oversized index is refused unread")

        // A save still works and replaces the refused index with a fresh owner-only file.
        try FileManager.default.removeItem(at: indexURL)
        try Data("x".utf8).write(to: root.appendingPathComponent("Mail"))
        _ = try store.save(makeSnapshot(name: "D.png"), in: root, appName: "Mail", organizeByApp: true)
        #expect(store.readIndex(in: root).sourceApps == ["D.png": "Mail"])
        let mode = try FileManager.default.attributesOfItem(atPath: indexURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test("Trash goes through the injected trasher and Undo restores from it")
    func injectedTrasher() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(trasher: fakeTrash(in: root))
        let item = try store.save(makeSnapshot(name: "T.png"), in: root, appName: nil, organizeByApp: false)
        let records = try store.trash([item], in: root)
        #expect(records.first?.trashedURL.path.hasPrefix(root.resolvingSymlinksInPath().path) == true)
        #expect(try store.scan(root: root).isEmpty)
        #expect(try store.restore(records, in: root) == 1)
    }

    @Test("A new unfiled capture never inherits a stale index entry with its name")
    func staleIndexEntryIsDropped() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"version":1,"sourceApps":{"N.png":"Safari"}}"#.utf8)
            .write(to: root.appendingPathComponent(LibraryIndex.fileName))
        let store = LibraryStore()
        _ = try store.save(makeSnapshot(name: "N.png"), in: root, appName: nil, organizeByApp: false)
        #expect(store.readIndex(in: root).sourceApps.isEmpty)
        #expect(store.readIndex(in: root).organizePlan(for: try store.scan(root: root)).isEmpty)
    }
}
