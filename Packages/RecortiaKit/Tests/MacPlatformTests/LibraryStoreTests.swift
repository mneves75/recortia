import Darwin
import Domain
import Foundation
import Testing

@testable import MacPlatform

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

        #expect(try store.restore(trashOutcome.records, in: root).isEmpty)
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
        #expect(try store.restore(partialOutcome.records, in: root).isEmpty)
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

    @Test("Property (200 SplitMix64 seeds): consecutive scans keep unchanged IDs and mint fresh IDs on replacement")
    func scanIdentityTracksReplacementSeparately() throws {
        struct LocalRNG: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore()
        var identities = LibraryStore.ScanIdentities()
        var expectedIDs: [String: UUID] = [:]
        var counter: UInt8 = 0

        for seed in 0..<200 {
            var rng = LocalRNG(state: UInt64(seed) &+ 0x1D57_0001)
            let slot = Int.random(in: 0..<4, using: &rng)
            let name = "capture-\(slot).png"
            let url = root.appendingPathComponent(name)
            let replaced: Bool
            switch Int.random(in: 0...3, using: &rng) {
            case 0:
                // Create if absent, otherwise leave unchanged.
                if expectedIDs[name] == nil {
                    counter &+= 1
                    try Data([0x89, 0x50, 0x4E, 0x47, counter]).write(to: url)
                }
                replaced = false
            case 1:
                // Unchanged rescan.
                replaced = false
            case 2:
                // Atomic same-name replacement via a fresh inode.
                counter &+= 1
                let temp = root.appendingPathComponent("tmp-\(seed)-\(slot).png")
                try Data([0x89, 0x50, 0x4E, 0x47, counter]).write(to: temp)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                try FileManager.default.moveItem(at: temp, to: url)
                replaced = true
            default:
                // Delete if present.
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                expectedIDs.removeValue(forKey: name)
                replaced = false
            }

            let scanned = try store.scan(root: root, identities: &identities)
            let byName = Dictionary(uniqueKeysWithValues: scanned.map { ($0.filename, $0.id) })
            for (existingName, oldID) in expectedIDs {
                if existingName == name && replaced {
                    let newID = try #require(byName[existingName])
                    #expect(newID != oldID, "seed \(seed): replaced \(existingName) reused old row ID")
                } else {
                    #expect(byName[existingName] == oldID, "seed \(seed): unchanged \(existingName) changed row ID")
                }
            }
            expectedIDs = byName
        }
    }

    @Test("getattrlistbulk scan pins exact ScanIdentities for openPinnedLibraryFile and trash")
    func getattrlistbulkMatchesStatAndFiltersExtensions() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("Xcode", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try payload.write(to: root.appendingPathComponent("shot.PNG"))
        try payload.write(to: root.appendingPathComponent("photo.JpEg"))
        try payload.write(to: sub.appendingPathComponent("nested.heic"))
        try Data("ignore me".utf8).write(to: root.appendingPathComponent("notes.txt"))
        try payload.write(to: root.appendingPathComponent(".dot.png"))

        let store = LibraryStore()
        var identities = LibraryStore.ScanIdentities()
        let items = try store.scan(root: root, identities: &identities)
        #expect(Set(items.map(\.relativePath)) == ["shot.PNG", "photo.JpEg", "Xcode/nested.heic"])

        // Every scanned item's getattrlistbulk identity (dev/ino/size/mtime/ctime) must match fstat in openPinnedLibraryFile.
        let rootFD = try LibraryStore.openLibraryRoot(root)
        defer { close(rootFD) }
        for item in items {
            let fd = try LibraryStore.openPinnedLibraryFile(item, inRootFD: rootFD, listedBy: identities)
            close(fd)
        }

        // Replacing one file on disk must fail closed with `.changed` under the prior ScanIdentities.
        let target = try #require(items.first(where: { $0.relativePath == "shot.PNG" }))
        let replaced = payload + Data([0x01, 0x02])
        try replaced.write(to: root.appendingPathComponent("shot.PNG"), options: .atomic)
        #expect(throws: LibraryStoreError.changed) {
            let fd = try LibraryStore.openPinnedLibraryFile(target, inRootFD: rootFD, listedBy: identities)
            close(fd)
        }
        let trashChanged = try store.trash([target], in: root, listedBy: identities)
        #expect(trashChanged.error == .changed)
        #expect(trashChanged.records.isEmpty)
    }

    @Test("getattrlistbulk parser triggers fallback on omitted attributes, ATTR_CMN_ERROR, or truncated records")
    func parseBulkRecordFailsClosedToFallback() {
        func makeRecord(commonattr: UInt32, fileattr: UInt32, truncateTo: Int? = nil) -> [UInt8] {
            var bytes = [UInt8]()
            func append<T>(_ value: T) {
                var v = value
                withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) }
            }
            let nameBytes = Array("shot.png\0".utf8)
            append(UInt32(0))  // length placeholder
            var aset = attribute_set_t()
            aset.commonattr = commonattr
            aset.fileattr = fileattr
            append(aset)
            let nameRefPos = bytes.count
            let fixedAfterNameRef =
                MemoryLayout<attrreference_t>.size + MemoryLayout<dev_t>.size + MemoryLayout<fsobj_type_t>.size
                + MemoryLayout<timespec>.size + MemoryLayout<timespec>.size + MemoryLayout<UInt64>.size
                + MemoryLayout<off_t>.size
            append(attrreference_t(attr_dataoffset: Int32(fixedAfterNameRef), attr_length: UInt32(nameBytes.count)))
            append(dev_t(1))
            append(fsobj_type_t(VREG.rawValue))
            append(timespec(tv_sec: 1_790_000_000, tv_nsec: 0))
            append(timespec(tv_sec: 1_790_000_000, tv_nsec: 0))
            append(UInt64(42))
            append(off_t(128))
            _ = nameRefPos
            bytes.append(contentsOf: nameBytes)
            let finalLen = truncateTo ?? bytes.count
            if finalLen < bytes.count { bytes = Array(bytes.prefix(finalLen)) }
            var len32 = UInt32(bytes.count)
            withUnsafeBytes(of: &len32) { raw in
                for i in 0..<4 { bytes[i] = raw[i] }
            }
            return bytes
        }

        // Valid complete record parses as `.file`.
        let valid = makeRecord(
            commonattr: LibraryStore.bulkRequiredCommon, fileattr: LibraryStore.bulkRequiredFile)
        valid.withUnsafeBytes { raw in
            var found: LibraryStore.Found?
            let (_, outcome) = unsafe LibraryStore.parseBulkRecord(
                in: raw, at: 0, folderName: nil, wantSubdirs: true, foundOut: &found)
            #expect(outcome == .file(relativePath: "shot.png", filename: "shot.png"))
            #expect(found?.meta.size == 128)
        }

        // Missing ATTR_CMN_CHGTIME must return `.needsFallback` rather than silently dropping the file.
        let missingCtime = makeRecord(
            commonattr: LibraryStore.bulkRequiredCommon & ~UInt32(ATTR_CMN_CHGTIME),
            fileattr: LibraryStore.bulkRequiredFile)
        missingCtime.withUnsafeBytes { raw in
            var found: LibraryStore.Found?
            let (_, outcome) = unsafe LibraryStore.parseBulkRecord(
                in: raw, at: 0, folderName: nil, wantSubdirs: true, foundOut: &found)
            #expect(outcome == .needsFallback)
        }

        // Missing ATTR_FILE_DATALENGTH on VREG must return `.needsFallback`.
        let missingSize = makeRecord(commonattr: LibraryStore.bulkRequiredCommon, fileattr: 0)
        missingSize.withUnsafeBytes { raw in
            var found: LibraryStore.Found?
            let (_, outcome) = unsafe LibraryStore.parseBulkRecord(
                in: raw, at: 0, folderName: nil, wantSubdirs: true, foundOut: &found)
            #expect(outcome == .needsFallback)
        }

        // Per-entry ATTR_CMN_ERROR must return `.needsFallback`.
        let entryErr = makeRecord(
            commonattr: LibraryStore.bulkRequiredCommon | UInt32(ATTR_CMN_ERROR),
            fileattr: LibraryStore.bulkRequiredFile)
        entryErr.withUnsafeBytes { raw in
            var found: LibraryStore.Found?
            let (_, outcome) = unsafe LibraryStore.parseBulkRecord(
                in: raw, at: 0, folderName: nil, wantSubdirs: true, foundOut: &found)
            #expect(outcome == .needsFallback)
        }

        // Truncated fixed-width common section must return `.needsFallback` without reading past recEndOffset.
        let truncated = makeRecord(
            commonattr: LibraryStore.bulkRequiredCommon, fileattr: LibraryStore.bulkRequiredFile,
            truncateTo: 4 + MemoryLayout<attribute_set_t>.size + 8)
        truncated.withUnsafeBytes { raw in
            var found: LibraryStore.Found?
            let (_, outcome) = unsafe LibraryStore.parseBulkRecord(
                in: raw, at: 0, folderName: nil, wantSubdirs: true, foundOut: &found)
            #expect(outcome == .needsFallback)
        }
    }

    @Test("Fallback readdir enumeration reads d_name in place without OOB and matches scan output")
    func fallbackEnumerationMatchesScanWithoutOOB() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("Safari", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        for i in 0..<200 {
            try payload.write(to: root.appendingPathComponent("a\(i).png"))
        }
        try Data("skip".utf8).write(to: root.appendingPathComponent("readme.txt"))
        try payload.write(to: root.appendingPathComponent(".hidden.png"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("sym.png"), withDestinationURL: root.appendingPathComponent("a0.png"))

        let rootFD = try LibraryStore.openLibraryRoot(root)
        defer { close(rootFD) }
        var subdirs: [String] = []
        var found: [LibraryStore.Found] = []
        try LibraryStore.enumerateDirectoryFallback(
            fd: rootFD, folderName: nil, collectSubdirs: &subdirs, into: &found)
        #expect(subdirs == ["Safari"])
        #expect(found.count == 200)
        #expect(Set(found.map(\.filename)) == Set((0..<200).map { "a\($0).png" }))
    }
}
