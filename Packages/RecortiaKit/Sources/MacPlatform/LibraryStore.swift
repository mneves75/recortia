import CoreGraphics
import Darwin
import Domain
import Foundation
import ImageIO
import Imaging

/// Errors reported by the opt-in sanitized local library store (ADR-015).
public enum LibraryStoreError: Error, Equatable, Sendable {
    case canceled
    case invalidRoot
    case unsafePath
    case writeFailed(SinkError)
    case trashFailed
    case restoreFailed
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
    private static let allowedExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]

    public init() {}

    package struct RootIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        package init(device: dev_t, inode: ino_t, birthSeconds: Int, birthNanoseconds: Int) {
            self.device = device
            self.inode = inode
            self.birthSeconds = birthSeconds
            self.birthNanoseconds = birthNanoseconds
        }
    }

    package func rootIdentity(at root: URL) -> RootIdentity? {
        var info = stat()
        guard root.isFileURL, unsafe lstat(root.path, &info) == 0,
            (info.st_mode & S_IFMT) == S_IFDIR
        else { return nil }
        return RootIdentity(
            device: info.st_dev, inode: info.st_ino,
            birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec)
    }

    /// Saves one sanitized `ShareSnapshot` into `root`, optionally inside a sanitized app subfolder.
    /// A task cancelled, or a `lease` revoked, before the write starts writes nothing; a write
    /// that started finishes.
    public func save(
        _ snapshot: ShareSnapshot, in root: URL, appName: String?, organizeByApp: Bool,
        lease: ExportLease = ExportLease()
    ) throws(LibraryStoreError) -> LibraryItem {
        let canonicalRoot = try validatedDirectory(root)
        guard !Task.isCancelled, !lease.isRevoked else { throw .canceled }  // before a folder names the app
        let folderName = organizeByApp ? LibraryFolderNameSanitizer.sanitize(appName) : nil
        let targetDir: URL
        if let folderName {
            let sub = canonicalRoot.appendingPathComponent(folderName, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            } catch let error as NSError
                where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError
            {
                // Existing subfolder: verify it is a real directory (not a symlink) below.
            } catch {
                throw .invalidRoot
            }
            targetDir = try validatedDirectory(sub, inside: canonicalRoot)
        } else {
            targetDir = canonicalRoot
        }

        // Preparing the folder can take long on a slow volume. A screen lock cancels meanwhile, and
        // a redaction revokes the lease of the pixels it hides.
        guard !Task.isCancelled,
            let written = lease.whileValid({
                Result { () throws(SinkError) in try FileSink().saveUnique(snapshot, in: targetDir) }
            })
        else { throw .canceled }
        let savedURL: URL
        do throws(SinkError) {
            savedURL = try written.get()
        } catch {
            throw .writeFailed(error)
        }
        let filename = savedURL.lastPathComponent
        let relative = folderName.map { "\($0)/\(filename)" } ?? filename
        return LibraryItem(
            relativePath: relative, filename: filename, folderName: folderName,
            createdAt: Date(), byteCount: Int64(snapshot.bytes.count))
    }

    /// Scans `root` and its immediate non-hidden, non-symlink subdirectories for image files.
    public func scan(root: URL) throws(LibraryStoreError) -> [LibraryItem] {
        var identities = ScanIdentities()
        return try scan(root: root, identities: &identities)
    }

    /// View identity lasts for consecutive scans of one Library. Never persist filesystem metadata.
    package struct ScanIdentities {
        fileprivate struct Entry: Hashable {
            let path: String
            let device: dev_t
            let inode: ino_t
            let changed: Int
            let nanoseconds: Int
        }

        fileprivate var rows: [Entry: UUID] = [:]
        package init() {}
    }

    package func scan(root: URL, identities: inout ScanIdentities) throws(LibraryStoreError) -> [LibraryItem] {
        let canonicalRoot = try validatedDirectory(root)
        var items: [LibraryItem] = []
        var next = ScanIdentities()
        guard let topEntries = try? FileManager.default.contentsOfDirectory(atPath: canonicalRoot.path).sorted()
        else { throw .invalidRoot }
        scanDirectory(
            canonicalRoot, names: topEntries, folderName: nil, into: &items, previous: identities, next: &next)
        for entry in topEntries {
            guard items.count < Self.maxItems else { break }
            guard !entry.hasPrefix("."), entry != ".", entry != ".." else { continue }
            let sub = canonicalRoot.appendingPathComponent(entry, isDirectory: true)
            // Skip symbolic-link or unsanitized entries so one hostile folder cannot hide valid captures.
            guard LibraryFolderNameSanitizer.sanitize(entry) == entry,
                let safeSub = try? validatedDirectory(sub, inside: canonicalRoot)
            else { continue }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: safeSub.path) else { continue }
            scanDirectory(
                safeSub, names: names.sorted(), folderName: entry, into: &items, previous: identities, next: &next)
        }
        identities = next
        items.sort { $0.createdAt > $1.createdAt }
        return items
    }

    /// Loads a bounded thumbnail for `item` inside `root` without following symlinks or blocking on
    /// FIFOs (ADR-015 §4). Validates format magic bytes, container structure, and `ImportLimits`
    /// via `ImageDecoder.decodeThumbnail`, streaming PNG scanlines directly into the thumbnail
    /// raster instead of allocating a full-resolution RGBA buffer. Safe to call off the main actor.
    public func loadThumbnail(for item: LibraryItem, in root: URL, maxPixelSize: Int = 360) -> CGImage? {
        guard maxPixelSize > 0, maxPixelSize <= 1024,
            let data = try? Self.readBoundedLibraryFile(relativePath: item.relativePath, in: root),
            let decoded = try? ImageDecoder.decodeThumbnail(data, maxPixelSize: maxPixelSize)
        else { return nil }
        return decoded.image
    }

    /// Opens `root` directly with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`
    /// (never resolving symlinks beforehand) so symlinked library roots are rejected fail-closed
    /// and multi-file operations can pin one directory descriptor across all reads.
    static func openLibraryRoot(_ root: URL) throws(LibraryStoreError) -> Int32 {
        guard root.isFileURL else { throw .invalidRoot }
        var rootPath = root.standardizedFileURL.path(percentEncoded: false)
        while rootPath.count > 1 && rootPath.hasSuffix("/") { rootPath.removeLast() }
        let rootFD = unsafe open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard rootFD >= 0 else { throw .invalidRoot }
        var rootStat = stat()
        guard unsafe fstat(rootFD, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            close(rootFD)
            throw .invalidRoot
        }
        return rootFD
    }

    /// Reads one regular file inside `root` using pinned `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`
    /// directory descriptors and `openat` so neither a symlinked root nor a concurrent subfolder
    /// symlink swap can escape `root`. Rejects files exceeding `ImportLimits.maxCompressedBytes`
    /// or growing while reading.
    static func readBoundedLibraryFile(relativePath: String, in root: URL) throws(LibraryStoreError) -> Data {
        let rootFD = try openLibraryRoot(root)
        defer { close(rootFD) }
        return try readBoundedLibraryFile(relativePath: relativePath, inRootFD: rootFD)
    }

    /// Opens one regular file relative to an already pinned `rootFD` without following symlinks
    /// and verifies `fstat` regular-file type and `ImportLimits.maxCompressedBytes`.
    static func openPinnedLibraryFile(relativePath: String, inRootFD rootFD: Int32) throws(LibraryStoreError) -> Int32 {
        let components = try validatedRelativeComponents(relativePath)

        let dirFD: Int32
        let closesDirFD: Bool
        if components.count == 2 {
            let subFD = unsafe openat(
                rootFD, components[0], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard subFD >= 0 else { throw .unsafePath }
            var subStat = stat()
            guard unsafe fstat(subFD, &subStat) == 0, (subStat.st_mode & S_IFMT) == S_IFDIR else {
                close(subFD)
                throw .unsafePath
            }
            dirFD = subFD
            closesDirFD = true
        } else {
            dirFD = rootFD
            closesDirFD = false
        }
        defer { if closesDirFD { close(dirFD) } }

        let leafFD = unsafe openat(dirFD, components.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard leafFD >= 0 else { throw .unsafePath }

        var st = stat()
        guard unsafe fstat(leafFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
            st.st_size > 0, st.st_size <= Int64(ImportLimits.maxCompressedBytes)
        else {
            close(leafFD)
            throw .unsafePath
        }
        return leafFD
    }

    package struct PinnedFileStamp: Equatable, Sendable {
        let size: Int64
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let ctimeSeconds: Int
        let ctimeNanoseconds: Int

        init(_ st: stat) {
            self.size = st.st_size
            self.mtimeSeconds = st.st_mtimespec.tv_sec
            self.mtimeNanoseconds = st.st_mtimespec.tv_nsec
            self.ctimeSeconds = st.st_ctimespec.tv_sec
            self.ctimeNanoseconds = st.st_ctimespec.tv_nsec
        }
    }

    /// Rewinds and reads the exact bounded contents of an already pinned regular file descriptor,
    /// rejecting concurrent size growth, replacement, or in-place rewrite (`size`/`mtime`/`ctime`).
    static func readPinnedLibraryFileWithStamp(
        _ leafFD: Int32, expectedStamp: PinnedFileStamp? = nil
    ) throws(LibraryStoreError) -> (data: Data, stamp: PinnedFileStamp) {
        guard lseek(leafFD, 0, SEEK_SET) == 0 else { throw .unsafePath }
        var st = stat()
        guard unsafe fstat(leafFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw .unsafePath }
        guard st.st_size > 0, st.st_size <= Int64(ImportLimits.maxCompressedBytes) else { throw .unsafePath }
        let stamp = PinnedFileStamp(st)
        if let expectedStamp, expectedStamp != stamp { throw .unsafePath }

        let targetCount = Int(st.st_size)
        var data = Data(count: targetCount)
        let readOK = unsafe data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < targetCount {
                let n = unsafe Darwin.read(leafFD, base.advanced(by: offset), targetCount - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            var extra: UInt8 = 0
            let tail = unsafe Darwin.read(leafFD, &extra, 1)
            return tail == 0
        }
        guard readOK else { throw .unsafePath }
        var after = stat()
        guard unsafe fstat(leafFD, &after) == 0, (after.st_mode & S_IFMT) == S_IFREG,
            PinnedFileStamp(after) == stamp
        else { throw .unsafePath }
        return (data, stamp)
    }

    /// Rewinds and reads the exact bounded contents of an already pinned regular file descriptor,
    /// rejecting concurrent size growth or replacement.
    static func readPinnedLibraryFile(_ leafFD: Int32) throws(LibraryStoreError) -> Data {
        try readPinnedLibraryFileWithStamp(leafFD).data
    }

    /// Reads one regular file relative to an already pinned `rootFD`.
    static func readBoundedLibraryFile(relativePath: String, inRootFD rootFD: Int32) throws(LibraryStoreError) -> Data {
        let leafFD = try openPinnedLibraryFile(relativePath: relativePath, inRootFD: rootFD)
        defer { close(leafFD) }
        return try readPinnedLibraryFile(leafFD)
    }

    public struct TrashOutcome: Equatable, Sendable {
        public var records: [LibraryTrashUndoRecord]
        public var error: LibraryStoreError?

        public init(records: [LibraryTrashUndoRecord] = [], error: LibraryStoreError? = nil) {
            self.records = records
            self.error = error
        }
    }

    /// Moves each validated item to the macOS Trash via `FileManager.trashItem(at:resultingItemURL:)`
    /// and returns every succeeded undo record alongside the first failure. Never calls permanent
    /// `removeItem`. Throws before mutating anything if `root` is invalid.
    public func trash(_ items: [LibraryItem], in root: URL) throws(LibraryStoreError) -> TrashOutcome {
        let canonicalRoot = try validatedDirectory(root)
        var records: [LibraryTrashUndoRecord] = []
        records.reserveCapacity(items.count)
        var firstError: LibraryStoreError?
        for item in items {
            let target: URL
            do throws(LibraryStoreError) {
                target = try validatedFile(relativePath: item.relativePath, inside: canonicalRoot)
            } catch {
                if firstError == nil { firstError = error }
                continue
            }
            var resulting: NSURL?
            do {
                try unsafe FileManager.default.trashItem(at: target, resultingItemURL: &resulting)
            } catch {
                if firstError == nil { firstError = .trashFailed }
                continue
            }
            if let trashedURL = resulting as URL? {
                records.append(
                    LibraryTrashUndoRecord(
                        originalRelativePath: item.relativePath, trashedURL: trashedURL, item: item))
            }
        }
        return TrashOutcome(records: records, error: firstError)
    }

    /// Restores previously trashed items back to their original paths inside `root`.
    /// Validates `trashedURL` is a regular file (never a symlink), refuses to overwrite an existing
    /// file or dangling symlink at the destination, and skips items already emptied from Trash.
    @discardableResult
    public func restore(_ records: [LibraryTrashUndoRecord], in root: URL) throws(LibraryStoreError) -> Int {
        let canonicalRoot = try validatedDirectory(root)
        var restored = 0
        for record in records {
            let components = try Self.validatedRelativeComponents(record.originalRelativePath)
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

    /// Returns items whose `createdAt` is strictly older than `age` relative to `now`.
    public static func itemsOlderThan(
        _ age: LibraryCleanupAge, from items: [LibraryItem], now: Date = Date()
    ) -> [LibraryItem] {
        let cutoff = age.cutoffDate(relativeTo: now)
        return items.filter { $0.createdAt < cutoff }
    }

    // MARK: - Descriptor & containment checks

    private func scanDirectory(
        _ dir: URL, names: [String], folderName: String?, into items: inout [LibraryItem],
        previous: ScanIdentities, next: inout ScanIdentities
    ) {
        for name in names {
            guard items.count < Self.maxItems else { break }
            guard !name.hasPrefix("."), name != ".", name != ".." else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            guard Self.allowedExtensions.contains(ext) else { continue }
            let url = dir.appendingPathComponent(name)
            var st = stat()
            guard unsafe lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let created = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            let relative = folderName.map { "\($0)/\(name)" } ?? name
            let key = ScanIdentities.Entry(
                path: relative, device: st.st_dev, inode: st.st_ino,
                changed: st.st_ctimespec.tv_sec, nanoseconds: st.st_ctimespec.tv_nsec)
            let id = previous.rows[key] ?? UUID()
            next.rows[key] = id
            items.append(
                LibraryItem(
                    id: id, relativePath: relative, filename: name, folderName: folderName,
                    createdAt: created, byteCount: st.st_size))
        }
    }

    private static func validatedRelativeComponents(_ relativePath: String) throws(LibraryStoreError) -> [String] {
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
        let components = try Self.validatedRelativeComponents(relativePath)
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
