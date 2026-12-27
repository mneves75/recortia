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

        let trashOutcome = try store.trash(scanned, in: root)
        #expect(trashOutcome.error == nil)
        #expect(trashOutcome.records.count == 1)
        #expect(try store.scan(root: root).isEmpty)

        let restoredCount = try store.restore(trashOutcome.records, in: root)
        #expect(restoredCount == 1)
        let afterRestore = try store.scan(root: root)
        #expect(afterRestore.count == 1)
        #expect(afterRestore.first?.relativePath == saved.relativePath)
    }

    // Failure mode: a copy withdrawn before its write still created the folder named after the app.
    @Test("A save whose permission was withdrawn leaves no app folder behind")
    func revokedSaveCreatesNoFolder() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = ExportLease()
        lease.revoke()
        #expect(throws: LibraryStoreError.canceled) {
            try LibraryStore().save(
                makeSnapshot(), in: root, appName: "Notes", organizeByApp: true, lease: lease)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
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

        let validURL = root.appendingPathComponent("valid-atomic.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validURL)
        defer { try? FileManager.default.removeItem(at: validURL) }
        let validItem = LibraryItem(
            relativePath: "valid-atomic.png", filename: "valid-atomic.png", folderName: nil,
            createdAt: Date(), byteCount: 4)
        let hostileItem = LibraryItem(
            relativePath: "../secret.png", filename: "secret.png", folderName: nil, createdAt: Date(), byteCount: 4)
        let partialOutcome = try store.trash([validItem, hostileItem], in: root)
        #expect(partialOutcome.error == .unsafePath)
        #expect(FileManager.default.fileExists(atPath: secretOutside.path))
        #expect(partialOutcome.records.map(\.originalRelativePath) == ["valid-atomic.png"])
        #expect(!FileManager.default.fileExists(atPath: validURL.path))
        let partialRestored = try store.restore(partialOutcome.records, in: root)
        #expect(partialRestored == 1)
        #expect(FileManager.default.fileExists(atPath: validURL.path))

        // SEC-43: loadThumbnail must reject non-PNG/JPEG payloads (e.g. GIF89a renamed .png) fail-closed.
        let gifBytes = Data([
            0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
            0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
            0x01, 0x00, 0x00, 0x02, 0x02, 0x44, 0x01, 0x00, 0x3B,
        ])
        let spoofedURL = root.appendingPathComponent("spoofed-gif.png")
        try gifBytes.write(to: spoofedURL)
        let spoofedItem = LibraryItem(
            relativePath: "spoofed-gif.png", filename: "spoofed-gif.png", folderName: nil,
            createdAt: Date(), byteCount: Int64(gifBytes.count))
        #expect(store.loadThumbnail(for: spoofedItem, in: root) == nil)

        // Spoofed HEIF, AVIF, SVG/XXE, AVI, and MP4 payloads renamed .png/.jpg must fail closed.
        let craftedPayloads: [(String, Data)] = [
            ("bad-heif.png", Data([0, 0, 0, 0x18] + Array("ftypheic".utf8) + Data(repeating: 0, count: 12))),
            ("bad-avif.jpg", Data([0, 0, 0, 0x18] + Array("ftypavif".utf8) + Data(repeating: 0, count: 12))),
            ("bad-svg.png", Data(#"<!DOCTYPE svg><svg onload="alert(1)"/>"#.utf8)),
            ("bad-avi.png", Data(Array("RIFF".utf8) + [0x20, 0, 0, 0] + Array("AVI LIST".utf8))),
            ("bad-mp4.jpg", Data([0, 0, 0, 0x18] + Array("ftypisom".utf8) + Data(repeating: 0, count: 12))),
        ]
        for (name, bytes) in craftedPayloads {
            try bytes.write(to: root.appendingPathComponent(name))
            let item = LibraryItem(
                relativePath: name, filename: name, folderName: nil,
                createdAt: Date(), byteCount: Int64(bytes.count))
            #expect(store.loadThumbnail(for: item, in: root) == nil, "accepted crafted payload: \(name)")
        }

        // Unsanitized subfolder names (leading/trailing spaces rewritten by LibraryFolderNameSanitizer)
        // must be skipped cleanly without hiding sibling valid captures.
        let cleanRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cleanRoot) }
        let badDir = cleanRoot.appendingPathComponent(" Unsafe ", isDirectory: true)
        let goodDir = cleanRoot.appendingPathComponent("Safari", isDirectory: true)
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: goodDir, withIntermediateDirectories: true)
        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47])
        try samplePNG.write(to: badDir.appendingPathComponent("ignored.png"))
        try samplePNG.write(to: goodDir.appendingPathComponent("kept.png"))
        let scanned = try store.scan(root: cleanRoot)
        #expect(scanned.map(\.relativePath) == ["Safari/kept.png"])
    }

    @Test("Consecutive scans keep unchanged IDs and replace IDs on same-name replacement (ADR-015)")
    func scanIdentityTracksReplacementSeparately() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore()
        var identities = LibraryStore.ScanIdentities()
        let file = root.appendingPathComponent("capture.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 1]).write(to: file)

        let first = try store.scan(root: root, identities: &identities)
        let second = try store.scan(root: root, identities: &identities)
        #expect(first.count == 1 && second.count == 1)
        #expect(first[0].id == second[0].id, "unchanged file must preserve its row ID")

        // Atomic same-name replacement via a fresh inode must get a new row ID.
        let replacement = root.appendingPathComponent("replacement.tmp")
        try Data([0x89, 0x50, 0x4E, 0x47, 2]).write(to: replacement)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: replacement, to: file)
        let third = try store.scan(root: root, identities: &identities)
        #expect(third.count == 1)
        #expect(third[0].id != first[0].id, "replaced file must receive a fresh row ID")
    }
}
