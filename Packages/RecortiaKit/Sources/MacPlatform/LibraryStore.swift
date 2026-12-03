import CoreGraphics
import Darwin
import Domain
import Foundation
import ImageIO

/// Errors reported by the opt-in sanitized local library store (ADR-015).
public enum LibraryStoreError: Error, Equatable, Sendable {
    case invalidRoot
    case unsafePath
    case writeFailed(SinkError)
    case trashFailed
    case restoreFailed
    case moveFailed
    case invalidFolderName
    /// The task asking for the write was cancelled (a lock or sleep) before it started.
    case cancelled
}

/// Plain-folder storage for sanitized `ShareSnapshot` captures (ADR-015).
///
/// Safety guarantees:
/// - Writes ONLY sanitized `ShareSnapshot` bytes via `FileSink.saveUnique` (never raw `ImageAsset`s).
/// - Scans at most 1 subfolder level under `root` with `O_NOFOLLOW | O_NONBLOCK`, rejecting symlinks
///   and dotfiles, capped at `maxItems`.
/// - Decodes thumbnails off-main via `O_NOFOLLOW | O_NONBLOCK` + `fstat` (`S_IFREG`, bounded bytes)
///   and bounded `CGImageSourceCreateThumbnailAtIndex`.
/// - Deletes strictly via `FileManager.default.trashItem(at:resultingItemURL:)`, returning exact
///   undo records so deleted items can be restored safely.
public struct LibraryStore: Sendable {
    public static let maxItems = 10_000
    private static let maxThumbnailFileBytes: Int64 = 64 * 1024 * 1024
    private static let allowedExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]
    private static let maxUniqueAttempts = 999

    /// Moves one validated file to a Trash and returns where it went.
    public typealias Trasher = @Sendable (URL) throws -> URL

    /// The macOS Trash via `FileManager.trashItem(at:resultingItemURL:)`; never `removeItem`.
    public static let systemTrash: Trasher = { url in
        var resulting: NSURL?
        try unsafe FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        guard let trashed = resulting as URL? else { throw CocoaError(.fileNoSuchFile) }
        return trashed
    }

    private let trasher: Trasher

    /// `trasher` exists for tests and the E2E runner, which must never fill the person's Trash.
    public init(trasher: @escaping Trasher = LibraryStore.systemTrash) {
        self.trasher = trasher
    }

    /// Saves one sanitized `ShareSnapshot` into `root`. With `organizeByApp` (the person's consent
    /// to app attribution, ADR-015 §3) it goes into the app's folder; when that folder cannot be
    /// used (say a plain file holds its name) it is saved unfiled and the app is remembered in the
    /// index so Organize Now can file it later. Without `organizeByApp` no app name is stored.
    public func save(
        _ snapshot: ShareSnapshot, in root: URL, appName: String?, organizeByApp: Bool
    ) throws(LibraryStoreError) -> LibraryItem {
        let canonicalRoot = try validatedDirectory(root)
        let app = organizeByApp ? LibraryFolderNameSanitizer.sanitize(appName) : nil
        let folderDir = app.flatMap { try? folderDirectory($0, in: canonicalRoot, create: true) }
        let folderName = folderDir == nil ? nil : app
        let savedURL: URL
        do throws(SinkError) {
            savedURL = try FileSink().saveUnique(snapshot, in: folderDir ?? canonicalRoot)
        } catch {
            throw .writeFailed(error)
        }
        let filename = savedURL.lastPathComponent
        if folderName == nil {
            // A new unfiled file never inherits an older entry that had the same name.
            let remembered = app
            let known = readIndex(in: canonicalRoot).sourceApps[filename]
            if remembered != nil || known != nil {
                updateIndex(in: canonicalRoot) { $0.sourceApps[filename] = remembered }
            }
        }
        return LibraryItem(
            relativePath: folderName.map { "\($0)/\(filename)" } ?? filename, filename: filename,
            folderName: folderName, createdAt: Date(), byteCount: Int64(snapshot.bytes.count))
    }

    /// Scans `root` and its immediate non-hidden, non-symlink subdirectories for image files.
    public func scan(root: URL) throws(LibraryStoreError) -> [LibraryItem] {
        let canonicalRoot = try validatedDirectory(root)
        var items: [LibraryItem] = []
        try scanDirectory(canonicalRoot, folderName: nil, into: &items)

        let topEntries = (try? FileManager.default.contentsOfDirectory(atPath: canonicalRoot.path)) ?? []
        for entry in topEntries.sorted() {
            guard items.count < Self.maxItems else { break }
            guard !entry.hasPrefix("."), entry != ".", entry != ".." else { continue }
            let sub = canonicalRoot.appendingPathComponent(entry, isDirectory: true)
            guard let safeSub = try? validatedDirectory(sub, inside: canonicalRoot) else { continue }
            try scanDirectory(safeSub, folderName: entry, into: &items)
        }
        items.sort { $0.createdAt > $1.createdAt }
        return items
    }

    /// Loads a bounded thumbnail for `item` inside `root` without following symlinks or blocking on
    /// FIFOs (ADR-015 §4). Safe to call off the main actor.
    public func loadThumbnail(for item: LibraryItem, in root: URL, maxPixelSize: Int = 360) -> CGImage? {
        guard maxPixelSize > 0, maxPixelSize <= 1024,
            let canonicalRoot = try? validatedDirectory(root),
            let fileURL = try? validatedFile(relativePath: item.relativePath, inside: canonicalRoot)
        else { return nil }
        let fd = unsafe open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard unsafe fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
            st.st_size > 0, st.st_size <= Self.maxThumbnailFileBytes
        else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: Int(Self.maxThumbnailFileBytes)), !data.isEmpty,
            let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Moves each item to the Trash through `trasher` (the macOS Trash unless injected).
    /// Never calls permanent `removeItem`.
    public func trash(_ items: [LibraryItem], in root: URL) throws(LibraryStoreError) -> [LibraryTrashUndoRecord] {
        var records: [LibraryTrashUndoRecord] = []
        try trash(items, in: root, recording: &records)
        return records
    }

    /// As `trash(_:in:)`, appending each record as its file goes, so a failure partway still
    /// leaves the caller an Undo for every file already in the Trash.
    public func trash(
        _ items: [LibraryItem], in root: URL, recording records: inout [LibraryTrashUndoRecord]
    ) throws(LibraryStoreError) {
        let canonicalRoot = try validatedDirectory(root)
        for item in items {
            let target = try validatedFile(relativePath: item.relativePath, inside: canonicalRoot)
            let trashedURL: URL
            do {
                trashedURL = try trasher(target)
            } catch {
                throw .trashFailed
            }
            records.append(
                LibraryTrashUndoRecord(originalRelativePath: item.relativePath, trashedURL: trashedURL, item: item))
        }
    }

    /// Restores previously trashed items back to their original paths inside `root`.
    /// Validates `trashedURL` is a regular file (never a symlink), refuses to overwrite an existing
    /// file or dangling symlink at the destination, and skips items already emptied from Trash.
    @discardableResult
    public func restore(_ records: [LibraryTrashUndoRecord], in root: URL) throws(LibraryStoreError) -> Int {
        let canonicalRoot = try validatedDirectory(root)
        var restored = 0
        for record in records {
            let components = try validatedRelativeComponents(record.originalRelativePath)
            guard record.trashedURL.isFileURL else { throw .unsafePath }
            var srcStat = stat()
            if unsafe lstat(record.trashedURL.path, &srcStat) != 0 {
                // Item may already have been emptied from Trash; continue restoring remaining items.
                continue
            }
            guard (srcStat.st_mode & S_IFMT) == S_IFREG else { throw .unsafePath }

            let destination = components.reduce(canonicalRoot) { $0.appendingPathComponent($1) }
            let parent = destination.deletingLastPathComponent()
            if parent.standardizedFileURL != canonicalRoot.standardizedFileURL {
                if !FileManager.default.fileExists(atPath: parent.path) {
                    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                }
                _ = try validatedDirectory(parent, inside: canonicalRoot)
            }
            var dstStat = stat()
            // `lstat` detects both real files and dangling symlinks so we never overwrite or follow one.
            guard unsafe lstat(destination.path, &dstStat) != 0 else { continue }
            do {
                try FileManager.default.moveItem(at: record.trashedURL, to: destination)
                restored += 1
            } catch {
                throw .restoreFailed
            }
        }
        return restored
    }

    /// The validated location of `item`: inside `root`, a regular file, never through a symlink.
    public func validatedFileURL(for item: LibraryItem, in root: URL) throws(LibraryStoreError) -> URL {
        try validatedFile(relativePath: item.relativePath, inside: try validatedDirectory(root))
    }

    /// Creates (or reuses) one app-level folder named by the sanitized `raw` and returns its name.
    public func createFolder(named raw: String, in root: URL) throws(LibraryStoreError) -> String {
        let canonicalRoot = try validatedDirectory(root)
        guard let name = LibraryFolderNameSanitizer.sanitize(raw), name == raw.trimmingCharacters(in: .whitespaces)
        else { throw .invalidFolderName }
        _ = try folderDirectory(name, in: canonicalRoot, create: true)
        return name
    }

    /// Moves `items` into the folder `folderName` (nil: the library root, Unfiled). An existing
    /// file is never replaced: a taken name gets the next free ` (n)` suffix, claimed atomically.
    /// Returns one record per moved item for Undo; items already in that folder are skipped.
    public func move(
        _ items: [LibraryItem], toFolder folderName: String?, in root: URL
    ) throws(LibraryStoreError) -> [LibraryMoveRecord] {
        var records: [LibraryMoveRecord] = []
        try move(items, toFolder: folderName, in: root, recording: &records)
        return records
    }

    /// As `move(_:toFolder:in:)`, appending each record as its file moves (see `trash`).
    public func move(
        _ items: [LibraryItem], toFolder folderName: String?, in root: URL,
        recording records: inout [LibraryMoveRecord]
    ) throws(LibraryStoreError) {
        let canonicalRoot = try validatedDirectory(root)
        if let folderName {
            guard LibraryFolderNameSanitizer.sanitize(folderName) == folderName else { throw .invalidFolderName }
        }
        let targetDir =
            try folderName.map { name throws(LibraryStoreError) in
                try folderDirectory(name, in: canonicalRoot, create: true)
            } ?? canonicalRoot
        // On a case-insensitive volume `safari` is the same folder as `Safari`.
        for item in items where !Self.sameFolder(item.folderName, folderName) {
            let source = try validatedFile(relativePath: item.relativePath, inside: canonicalRoot)
            let placed = try claimRename(from: source, named: source.lastPathComponent, in: targetDir)
            records.append(
                LibraryMoveRecord(
                    fromRelativePath: item.relativePath,
                    toRelativePath: folderName.map { "\($0)/\(placed)" } ?? placed))
        }
    }

    private static func sameFolder(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.caseInsensitiveCompare(b) == .orderedSame
    }

    /// Applies an Organize Now plan: each unfiled item goes to its recorded app folder.
    public func organize(_ plan: [LibraryOrganizeMove], in root: URL) throws(LibraryStoreError) -> [LibraryMoveRecord] {
        var records: [LibraryMoveRecord] = []
        try organize(plan, in: root, recording: &records)
        return records
    }

    /// As `organize(_:in:)`, appending each record as its file moves (see `trash`).
    public func organize(
        _ plan: [LibraryOrganizeMove], in root: URL, recording records: inout [LibraryMoveRecord]
    ) throws(LibraryStoreError) {
        for move in plan {
            try self.move([move.item], toFolder: move.folderName, in: root, recording: &records)
        }
    }

    /// Reverses move records, newest first. A record whose old path is taken again, or whose file
    /// is gone, is skipped rather than replacing anything. Returns how many files went back.
    @discardableResult
    public func undoMoves(_ records: [LibraryMoveRecord], in root: URL) throws(LibraryStoreError) -> Int {
        let canonicalRoot = try validatedDirectory(root)
        var restored = 0
        for record in records.reversed() {
            let from = try validatedRelativeComponents(record.fromRelativePath)
            guard let current = try? validatedFile(relativePath: record.toRelativePath, inside: canonicalRoot) else {
                continue
            }
            let targetDir =
                try from.count == 2
                ? folderDirectory(from[0], in: canonicalRoot, create: true) : canonicalRoot
            let destination = targetDir.appendingPathComponent(from[from.count - 1])
            let result = unsafe renamex_np(current.path, destination.path, UInt32(RENAME_EXCL))
            if result == 0 {
                restored += 1
            } else if errno != EEXIST {
                throw .moveFailed
            }
        }
        return restored
    }

    /// The source-app index, validated; empty when missing, unreadable, oversized or a symlink.
    public func readIndex(in root: URL) -> LibraryIndex {
        guard let canonicalRoot = try? validatedDirectory(root) else { return LibraryIndex() }
        let path = canonicalRoot.appendingPathComponent(LibraryIndex.fileName).path
        let fd = unsafe open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return LibraryIndex() }
        defer { close(fd) }
        var st = stat()
        guard unsafe fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
            st.st_size > 0, st.st_size <= Int64(LibraryIndex.maxBytes)
        else { return LibraryIndex() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: LibraryIndex.maxBytes + 1),
            data.count <= LibraryIndex.maxBytes,
            let index = try? JSONDecoder().decode(LibraryIndex.self, from: data)
        else { return LibraryIndex() }
        return index.validated()
    }

    /// Returns items whose `createdAt` is strictly older than `age` relative to `now`.
    public static func itemsOlderThan(
        _ age: LibraryCleanupAge, from items: [LibraryItem], now: Date = Date()
    ) -> [LibraryItem] {
        let cutoff = age.cutoffDate(relativeTo: now)
        return items.filter { $0.createdAt < cutoff }
    }

    // MARK: - Descriptor & containment checks

    private func scanDirectory(
        _ dir: URL, folderName: String?, into items: inout [LibraryItem]
    ) throws(LibraryStoreError) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names.sorted() {
            guard items.count < Self.maxItems else { break }
            guard !name.hasPrefix("."), name != ".", name != ".." else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            guard Self.allowedExtensions.contains(ext) else { continue }
            let url = dir.appendingPathComponent(name)
            var st = stat()
            guard unsafe lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let created = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            let relative = folderName.map { "\($0)/\(name)" } ?? name
            items.append(
                LibraryItem(
                    relativePath: relative, filename: name, folderName: folderName,
                    createdAt: created, byteCount: st.st_size))
        }
    }

    /// The real (non-symlink) directory for an app folder directly under `root`.
    private func folderDirectory(_ name: String, in root: URL, create: Bool) throws(LibraryStoreError) -> URL {
        guard LibraryFolderNameSanitizer.sanitize(name) == name else { throw .invalidFolderName }
        let sub = root.appendingPathComponent(name, isDirectory: true)
        if create {
            let made = unsafe mkdir(sub.path, 0o700)
            guard made == 0 || errno == EEXIST else { throw .invalidRoot }
        }
        return try validatedDirectory(sub, inside: root)
    }

    /// Renames `source` into `dir` under `name` or its next free ` (n)` variant, atomically
    /// refusing any existing entry (`RENAME_EXCL`). Returns the name it took.
    private func claimRename(from source: URL, named name: String, in dir: URL) throws(LibraryStoreError) -> String {
        for attempt in 1...Self.maxUniqueAttempts {
            let candidate = ExportFilename.deduplicated(name, attempt: attempt)
            let destination = dir.appendingPathComponent(candidate)
            if unsafe renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            guard errno == EEXIST else { throw .moveFailed }
        }
        throw .moveFailed
    }

    /// Read-modify-write of the index through a fresh owner-only file renamed into place, so a
    /// planted symlink at the index path is replaced, never followed. Best effort: the index is a
    /// convenience for Organize Now, never needed to read the library.
    private func updateIndex(in root: URL, _ change: (inout LibraryIndex) -> Void) {
        var index = readIndex(in: root)
        change(&index)
        if index.sourceApps.count > LibraryIndex.maxEntries {
            // Forget entries whose file has left the root first, then the oldest names.
            index.sourceApps = index.sourceApps.filter {
                FileManager.default.fileExists(atPath: root.appendingPathComponent($0.key).path)
            }
            while index.sourceApps.count > LibraryIndex.maxEntries, let first = index.sourceApps.keys.min() {
                index.sourceApps.removeValue(forKey: first)
            }
        }
        guard let data = try? JSONEncoder().encode(index), data.count <= LibraryIndex.maxBytes else { return }
        let temp = root.appendingPathComponent(".recortia-library-\(UUID().uuidString).tmp")
        let fd = unsafe open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        let written = unsafe data.withUnsafeBytes { buffer in unsafe write(fd, buffer.baseAddress, buffer.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced,
            unsafe rename(temp.path, root.appendingPathComponent(LibraryIndex.fileName).path) == 0
        else {
            unsafe unlink(temp.path)
            return
        }
    }

    private func validatedRelativeComponents(_ relativePath: String) throws(LibraryStoreError) -> [String] {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(components.count),
            components.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0 != "." && $0 != ".." })
        else {
            throw .unsafePath
        }
        if components.count == 2 {
            guard LibraryFolderNameSanitizer.sanitize(components[0]) == components[0] else { throw .unsafePath }
        }
        let ext = (components.last! as NSString).pathExtension.lowercased()
        guard Self.allowedExtensions.contains(ext) else { throw .unsafePath }
        return components
    }

    private func validatedDirectory(_ url: URL, inside parent: URL? = nil) throws(LibraryStoreError) -> URL {
        guard url.isFileURL else { throw .invalidRoot }
        let fd = unsafe open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw .invalidRoot }
        defer { close(fd) }
        var st = stat()
        guard unsafe fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw .invalidRoot }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        if let parent {
            let prefix = parent.path.hasSuffix("/") ? parent.path : parent.path + "/"
            guard resolved.path.hasPrefix(prefix) else { throw .unsafePath }
        }
        return resolved
    }

    private func validatedFile(relativePath: String, inside root: URL) throws(LibraryStoreError) -> URL {
        let components = try validatedRelativeComponents(relativePath)
        if components.count == 2 {
            _ = try validatedDirectory(root.appendingPathComponent(components[0], isDirectory: true), inside: root)
        }
        let target = components.reduce(root) { $0.appendingPathComponent($1) }
        var st = stat()
        guard unsafe lstat(target.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw .unsafePath
        }
        let resolved = target.resolvingSymlinksInPath().standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard resolved.path.hasPrefix(prefix) else { throw .unsafePath }
        return resolved
    }
}
