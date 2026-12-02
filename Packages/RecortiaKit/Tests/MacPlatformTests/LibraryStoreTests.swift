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

        let store = LibraryStore()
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

    @Test("Age-based cleanup selects strictly older captures")
    func ageBasedCleanupFilter() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = LibraryItem(
            relativePath: "a.png", filename: "a.png", folderName: nil,
            createdAt: now.addingTimeInterval(-3 * 86_400), byteCount: 10)
        let old10d = LibraryItem(
            relativePath: "b.png", filename: "b.png", folderName: nil,
            createdAt: now.addingTimeInterval(-10 * 86_400), byteCount: 10)
        let old40d = LibraryItem(
            relativePath: "c.png", filename: "c.png", folderName: nil,
            createdAt: now.addingTimeInterval(-40 * 86_400), byteCount: 10)

        let older7 = LibraryStore.itemsOlderThan(.sevenDays, from: [recent, old10d, old40d], now: now)
        #expect(Set(older7.map(\.filename)) == ["b.png", "c.png"])

        let older30 = LibraryStore.itemsOlderThan(.thirtyDays, from: [recent, old10d, old40d], now: now)
        #expect(Set(older30.map(\.filename)) == ["c.png"])
    }
}
