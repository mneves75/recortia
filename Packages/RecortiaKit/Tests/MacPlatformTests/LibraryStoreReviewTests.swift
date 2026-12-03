import Domain
import Foundation
import MacPlatform
import Testing

/// Independent review checks of the 0.20.0 library store (ADR-015 amendment).
@Suite("Library store review (ADR-015 amendment)")
struct LibraryStoreReviewTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-lib-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func snapshot(_ name: String) -> ShareSnapshot {
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x00])
        return ShareSnapshot(
            documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
            pixelSize: PixelSize(width: 1, height: 1), bytes: bytes, filename: ExportName(literal: name))
    }

    private func fakeTrash(in dir: URL, failingOn failing: String? = nil) -> LibraryStore.Trasher {
        { url in
            if url.lastPathComponent == failing { throw CocoaError(.fileWriteNoPermission) }
            let bin = dir.appendingPathComponent(".Bin-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let target = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
    }

    @Test("A symlink planted at the index path is replaced, never written through")
    func plantedIndexSymlinkIsReplaced() throws {
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let victim = outside.appendingPathComponent("victim.json")
        try Data("victim".utf8).write(to: victim)
        let indexURL = root.appendingPathComponent(LibraryIndex.fileName)
        try FileManager.default.createSymbolicLink(at: indexURL, withDestinationURL: victim)

        let store = LibraryStore()
        // A plain file holds the app folder's name, so the capture is saved unfiled and indexed.
        try Data("x".utf8).write(to: root.appendingPathComponent("Mail"))
        _ = try store.save(snapshot("A.png"), in: root, appName: "Mail", organizeByApp: true)

        #expect(try Data(contentsOf: victim) == Data("victim".utf8), "the symlink target is untouched")
        let attrs = try FileManager.default.attributesOfItem(atPath: indexURL.path)
        #expect(attrs[.type] as? FileAttributeType == .typeRegular, "the index is now a regular file")
        #expect(store.readIndex(in: root).sourceApps == ["A.png": "Mail"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty, "no temp file is left behind")
    }

    @Test("Two same-named captures moved into one folder both survive under distinct names")
    func sameNamedMovesNeverOverwrite() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore()
        let a = try store.save(snapshot("Same.png"), in: root, appName: "Alpha", organizeByApp: true)
        let b = try store.save(snapshot("Same.png"), in: root, appName: "Beta", organizeByApp: true)
        let records = try store.move([a, b], toFolder: nil, in: root)
        #expect(records.count == 2)
        #expect(Set(records.map(\.toRelativePath)).count == 2, "distinct destinations")
        #expect(try store.scan(root: root).filter { $0.folderName == nil }.count == 2)
        #expect(try store.undoMoves(records, in: root) == 2)
        #expect(try store.scan(root: root).map(\.relativePath).sorted() == ["Alpha/Same.png", "Beta/Same.png"])
    }

    @Test("Undo never follows an app folder that was swapped for a symlink")
    func undoRefusesSymlinkedFolder() throws {
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let store = LibraryStore()
        let item = try store.save(snapshot("X.png"), in: root, appName: "Design", organizeByApp: true)
        let records = try store.move([item], toFolder: nil, in: root)
        let design = root.appendingPathComponent("Design")
        try FileManager.default.removeItem(at: design)
        try FileManager.default.createSymbolicLink(at: design, withDestinationURL: outside)

        #expect(throws: LibraryStoreError.self) { _ = try store.undoMoves(records, in: root) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("X.png").path))
    }

    @Test("New Folder over an existing regular file is refused and the file is untouched")
    func createFolderOverFileRefused() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocker = root.appendingPathComponent("Design")
        try Data("keep".utf8).write(to: blocker)
        #expect(throws: LibraryStoreError.self) { _ = try LibraryStore().createFolder(named: "Design", in: root) }
        #expect(try Data(contentsOf: blocker) == Data("keep".utf8))
    }

    // MARK: - "One Undo step" under partial failure

    @Test("An Organize Now that fails partway leaves no file moved without an Undo record")
    func organizePartialFailureKeepsUndo() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore()
        let a = try store.save(snapshot("A.png"), in: root, appName: "Alpha", organizeByApp: false)
        let b = try store.save(snapshot("B.png"), in: root, appName: "Beta", organizeByApp: false)
        // A regular file holds the second folder's name, so its move fails.
        try Data("x".utf8).write(to: root.appendingPathComponent("Beta"))
        let plan = [
            LibraryOrganizeMove(item: a, folderName: "Alpha"), LibraryOrganizeMove(item: b, folderName: "Beta"),
        ]

        var records: [LibraryMoveRecord] = []
        var threw = false
        do { try store.organize(plan, in: root, recording: &records) } catch { threw = true }
        let aMoved = !FileManager.default.fileExists(atPath: root.appendingPathComponent("A.png").path)
        #expect(
            !aMoved || records.contains { $0.fromRelativePath == "A.png" },
            "A moved (threw: \(threw)) but no Undo record came back for it")
        #expect(threw, "the failure is still reported")
    }

    @Test("A Trash batch that fails partway leaves no file trashed without an Undo record")
    func trashPartialFailureKeepsUndo() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(trasher: fakeTrash(in: root, failingOn: "B.png"))
        let a = try store.save(snapshot("A.png"), in: root, appName: nil, organizeByApp: false)
        let b = try store.save(snapshot("B.png"), in: root, appName: nil, organizeByApp: false)

        var records: [LibraryTrashUndoRecord] = []
        var threw = false
        do { try store.trash([a, b], in: root, recording: &records) } catch { threw = true }
        let aGone = !FileManager.default.fileExists(atPath: root.appendingPathComponent("A.png").path)
        #expect(
            !aGone || records.contains { $0.originalRelativePath == "A.png" },
            "A went to the Trash (threw: \(threw)) but no Undo record came back for it")
        #expect(threw, "the failure is still reported")
    }
}
