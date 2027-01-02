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
    /// The file is not the one the list showed.
    case changed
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
        fileprivate struct Entry {
            let id: UUID
            let device: dev_t
            let inode: ino_t
            let size: off_t
            let modified: timespec
            let changed: timespec

            init(id: UUID, device: dev_t, inode: ino_t, size: off_t, modified: timespec, changed: timespec) {
                self.id = id
                (self.device, self.inode, self.size) = (device, inode, size)
                (self.modified, self.changed) = (modified, changed)
            }

            /// The same file with the same contents. Its attributes may differ: opening a file in
            /// another app or tagging it in Finder changes only those.
            func holds(_ info: stat) -> Bool {
                device == info.st_dev && inode == info.st_ino && size == info.st_size
                    && modified.tv_sec == info.st_mtimespec.tv_sec && modified.tv_nsec == info.st_mtimespec.tv_nsec
            }

            func isUntouched(_ file: FoundMeta) -> Bool {
                device == file.device && inode == file.inode && size == file.size
                    && modified.tv_sec == file.modified.tv_sec && modified.tv_nsec == file.modified.tv_nsec
                    && changed.tv_sec == file.changed.tv_sec && changed.tv_nsec == file.changed.tv_nsec
            }
        }

        /// By path relative to the folder.
        fileprivate var rows: [String: Entry] = [:]
        package init() {}

        /// Whether `info` is of the file that the row of `item` showed.
        fileprivate func shows(_ item: LibraryItem, in info: stat) -> Bool {
            guard let row = rows[item.relativePath], row.id == item.id else { return false }
            return row.holds(info)
        }
    }

    package func scan(root: URL, identities: inout ScanIdentities) throws(LibraryStoreError) -> [LibraryItem] {
        let rootFD = try Self.openLibraryRoot(root)
        defer { close(rootFD) }
        var found: [Found] = []
        var subdirs: [String] = []
        try Self.enumerateDirectory(fd: rootFD, folderName: nil, collectSubdirs: &subdirs, into: &found)
        for entry in subdirs {
            guard LibraryFolderNameSanitizer.sanitize(entry) == entry else { continue }
            let subFD = unsafe openat(
                rootFD, entry, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard subFD >= 0 else { continue }
            defer { close(subFD) }
            var subStat = stat()
            guard unsafe fstat(subFD, &subStat) == 0, (subStat.st_mode & S_IFMT) == S_IFDIR else { continue }
            var ignoredSubdirs: [String] = []
            try? Self.enumerateDirectory(fd: subFD, folderName: entry, collectSubdirs: &ignoredSubdirs, into: &found)
        }
        // The newest come first (tie-broken by relativePath for determinism), so a folder over the
        // limit hides its oldest captures.
        found.sort {
            let a = $0.meta.modified
            let b = $1.meta.modified
            if a.tv_sec != b.tv_sec { return a.tv_sec > b.tv_sec }
            if a.tv_nsec != b.tv_nsec { return a.tv_nsec > b.tv_nsec }
            return $0.relativePath < $1.relativePath
        }
        var next = ScanIdentities()
        next.rows.reserveCapacity(min(found.count, Self.maxItems))
        let items = found.prefix(Self.maxItems).map { file in
            let previous = identities.rows[file.relativePath]
            let id = previous.flatMap { $0.isUntouched(file.meta) ? $0.id : nil } ?? UUID()
            next.rows[file.relativePath] = .init(
                id: id, device: file.meta.device, inode: file.meta.inode, size: file.meta.size,
                modified: file.meta.modified, changed: file.meta.changed)
            return LibraryItem(
                id: id, relativePath: file.relativePath, filename: file.filename, folderName: file.folderName,
                createdAt: Date(timeIntervalSince1970: TimeInterval(file.meta.modified.tv_sec)),
                byteCount: file.meta.size)
        }
        identities = next
        return items
    }

    /// Loads a bounded thumbnail for `item` inside `root` without following symlinks or blocking on
    /// FIFOs (ADR-015 §4). Validates format magic bytes, container structure, and `ImportLimits`
    /// via `ImageDecoder.decodeThumbnail`, streaming PNG scanlines directly into the thumbnail
    /// raster instead of allocating a full-resolution RGBA buffer. Safe to call off the main actor.
    public func loadThumbnail(for item: LibraryItem, in root: URL, maxPixelSize: Int = 360) -> CGImage? {
        guard maxPixelSize > 0, maxPixelSize <= 1024,
            let data = try? Self.readBoundedLibraryFile(item, in: root),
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
    static func readBoundedLibraryFile(_ item: LibraryItem, in root: URL) throws(LibraryStoreError) -> Data {
        let rootFD = try openLibraryRoot(root)
        defer { close(rootFD) }
        return try readBoundedLibraryFile(item, inRootFD: rootFD)
    }

    /// Opens one regular file relative to an already pinned `rootFD` without following symlinks
    /// and verifies `fstat` regular-file type, optional `ScanIdentities` match (`.changed`), and
    /// `ImportLimits.maxCompressedBytes`.
    static func openPinnedLibraryFile(
        _ item: LibraryItem, inRootFD rootFD: Int32, listedBy identities: ScanIdentities? = nil
    ) throws(LibraryStoreError) -> Int32 {
        let components = try validatedRelativeComponents(item.relativePath)
        let notThere: LibraryStoreError = identities == nil ? .unsafePath : .changed

        let dirFD: Int32
        let closesDirFD: Bool
        if components.count == 2 {
            let subFD = unsafe openat(
                rootFD, components[0], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard subFD >= 0 else { throw notThere }
            var subStat = stat()
            guard unsafe fstat(subFD, &subStat) == 0, (subStat.st_mode & S_IFMT) == S_IFDIR else {
                close(subFD)
                throw notThere
            }
            dirFD = subFD
            closesDirFD = true
        } else {
            dirFD = rootFD
            closesDirFD = false
        }
        defer { if closesDirFD { close(dirFD) } }

        let leafFD = unsafe openat(dirFD, components.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard leafFD >= 0 else { throw notThere }

        var st = stat()
        guard unsafe fstat(leafFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(leafFD)
            throw notThere
        }
        if let identities, !identities.shows(item, in: st) {
            close(leafFD)
            throw .changed
        }
        guard st.st_size > 0, st.st_size <= Int64(ImportLimits.maxCompressedBytes) else {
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

    /// Reads one regular file relative to an already pinned `rootFD`. With `identities`, a file that is
    /// no longer the one its row showed is `.changed`. The opened file is checked, so another one put
    /// in its place later is never read.
    static func readBoundedLibraryFile(
        _ item: LibraryItem, inRootFD rootFD: Int32, listedBy identities: ScanIdentities? = nil
    ) throws(LibraryStoreError) -> Data {
        let leafFD = try openPinnedLibraryFile(item, inRootFD: rootFD, listedBy: identities)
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
    /// `removeItem`. Throws before mutating anything if `root` is invalid. With `identities`, a file
    /// that is no longer the one its row showed stays where it is.
    package func trash(
        _ items: [LibraryItem], in root: URL, listedBy identities: ScanIdentities? = nil
    ) throws(LibraryStoreError) -> TrashOutcome {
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
            var info = stat()
            guard unsafe lstat(target.path, &info) == 0, identities?.shows(item, in: info) != false else {
                if firstError == nil { firstError = .changed }
                continue
            }
            var resulting: NSURL?
            do {
                try unsafe FileManager.default.trashItem(at: target, resultingItemURL: &resulting)
            } catch {
                if firstError == nil { firstError = .trashFailed }
                continue
            }
            // Read where it is now: another file can have taken the path since the check above, and Undo
            // must bring back the one that was moved.
            if let trashedURL = resulting as URL?, unsafe lstat(trashedURL.path, &info) == 0 {
                records.append(
                    LibraryTrashUndoRecord(
                        originalRelativePath: item.relativePath, trashedURL: trashedURL, inode: info.st_ino,
                        item: item))
            }
        }
        return TrashOutcome(records: records, error: firstError)
    }

    /// Restores previously trashed items back to their original paths inside `root`.
    /// Validates `trashedURL` is a regular file (never a symlink), refuses to overwrite an existing
    /// file or dangling symlink at the destination, and skips items already emptied from Trash.
    /// Returns the records still in the Trash because another file now has their name.
    public func restore(
        _ records: [LibraryTrashUndoRecord], in root: URL
    ) throws(LibraryStoreError) -> [LibraryTrashUndoRecord] {
        let canonicalRoot = try validatedDirectory(root)
        var blocked: [LibraryTrashUndoRecord] = []
        for record in records {
            let components = try Self.validatedRelativeComponents(record.originalRelativePath)
            guard record.trashedURL.isFileURL else { throw .unsafePath }
            var srcStat = stat()
            guard unsafe lstat(record.trashedURL.path, &srcStat) == 0, srcStat.st_ino == record.inode else {
                // Emptied from the Trash, where another file may have its name now; restore the others.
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
            guard unsafe lstat(destination.path, &dstStat) != 0 else {
                blocked.append(record)
                continue
            }
            do {
                try FileManager.default.moveItem(at: record.trashedURL, to: destination)
            } catch {
                throw .restoreFailed
            }
        }
        return blocked
    }

    /// Returns items whose `createdAt` is strictly older than `age` relative to `now`.
    public static func itemsOlderThan(
        _ age: LibraryCleanupAge, from items: [LibraryItem], now: Date = Date()
    ) -> [LibraryItem] {
        let cutoff = age.cutoffDate(relativeTo: now)
        return items.filter { $0.createdAt < cutoff }
    }

    // MARK: - Descriptor & containment checks

    struct FoundMeta {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: timespec
        let changed: timespec

        init(_ info: stat) {
            self.device = info.st_dev
            self.inode = info.st_ino
            self.size = info.st_size
            self.modified = info.st_mtimespec
            self.changed = info.st_ctimespec
        }

        init(device: dev_t, inode: ino_t, size: off_t, modified: timespec, changed: timespec) {
            self.device = device
            self.inode = inode
            self.size = size
            self.modified = modified
            self.changed = changed
        }
    }

    struct Found {
        let relativePath: String
        let filename: String
        let folderName: String?
        let meta: FoundMeta
    }

    enum BulkRecordOutcome: Equatable {
        case file(relativePath: String, filename: String)
        case subdir(String)
        case skip
        case needsFallback
    }

    static let bulkRequiredCommon =
        UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE)
        | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_CHGTIME) | UInt32(ATTR_CMN_FILEID)
    static let bulkRequiredFile = UInt32(ATTR_FILE_DATALENGTH)
    private static let bulkFixedCommonSize =
        MemoryLayout<attrreference_t>.size + MemoryLayout<dev_t>.size + MemoryLayout<fsobj_type_t>.size
        + MemoryLayout<timespec>.size + MemoryLayout<timespec>.size + MemoryLayout<UInt64>.size

    /// Checks whether a UTF-8 filename ends with an allowed image extension (`png`, `jpg`, `jpeg`, `heic`)
    /// case-insensitively without bridging to `NSString`.
    private static func hasAllowedExtension(_ name: UnsafePointer<UInt8>, length: Int) -> Bool {
        var dot = length - 1
        while dot >= 0, unsafe name[dot] != 0x2E { dot -= 1 }
        guard dot > 0 else { return false }
        let extLen = length - dot - 1
        let e = unsafe name.advanced(by: dot + 1)
        switch extLen {
        case 3:
            let c0 = unsafe e[0] | 0x20, c1 = unsafe e[1] | 0x20, c2 = unsafe e[2] | 0x20
            return (c0 == 0x70 && c1 == 0x6E && c2 == 0x67)  // png
                || (c0 == 0x6A && c1 == 0x70 && c2 == 0x67)  // jpg
        case 4:
            let c0 = unsafe e[0] | 0x20, c1 = unsafe e[1] | 0x20, c2 = unsafe e[2] | 0x20, c3 = unsafe e[3] | 0x20
            return (c0 == 0x6A && c1 == 0x70 && c2 == 0x65 && c3 == 0x67)  // jpeg
                || (c0 == 0x68 && c1 == 0x65 && c2 == 0x69 && c3 == 0x63)  // heic
        default:
            return false
        }
    }

    /// Parses one `getattrlistbulk` record starting at `recStartOffset` in `raw`.
    /// Returns `.needsFallback` whenever any required attribute is omitted, an entry error flag is
    /// set, or the record is truncated so the caller falls back to `fdopendir` + `fstatat` without
    /// silently losing valid files.
    static func parseBulkRecord(
        in raw: UnsafeRawBufferPointer, at recStartOffset: Int, folderName: String?, wantSubdirs: Bool,
        foundOut: inout Found?
    ) -> (nextOffset: Int, outcome: BulkRecordOutcome) {
        guard recStartOffset + 4 <= raw.count, let base = raw.baseAddress else {
            return (raw.count, .needsFallback)
        }
        let recLen = Int(unsafe base.loadUnaligned(fromByteOffset: recStartOffset, as: UInt32.self))
        guard recLen >= 4 + MemoryLayout<attribute_set_t>.size, recStartOffset + recLen <= raw.count else {
            return (raw.count, .needsFallback)
        }
        let recEndOffset = recStartOffset + recLen
        var cur = recStartOffset + 4
        let ret = unsafe base.loadUnaligned(fromByteOffset: cur, as: attribute_set_t.self)
        cur += MemoryLayout<attribute_set_t>.size

        // Per-entry error or omitted required common attribute -> fail closed to fstatat fallback.
        if (ret.commonattr & UInt32(ATTR_CMN_ERROR)) != 0 { return (recEndOffset, .needsFallback) }
        guard (ret.commonattr & bulkRequiredCommon) == bulkRequiredCommon,
            cur + bulkFixedCommonSize <= recEndOffset
        else { return (recEndOffset, .needsFallback) }

        let nameRefPos = cur
        let nameRef = unsafe base.loadUnaligned(fromByteOffset: cur, as: attrreference_t.self)
        cur += MemoryLayout<attrreference_t>.size
        let dev = unsafe base.loadUnaligned(fromByteOffset: cur, as: dev_t.self)
        cur += MemoryLayout<dev_t>.size
        let objType = unsafe base.loadUnaligned(fromByteOffset: cur, as: fsobj_type_t.self)
        cur += MemoryLayout<fsobj_type_t>.size
        let mtime = unsafe base.loadUnaligned(fromByteOffset: cur, as: timespec.self)
        cur += MemoryLayout<timespec>.size
        let ctime = unsafe base.loadUnaligned(fromByteOffset: cur, as: timespec.self)
        cur += MemoryLayout<timespec>.size
        let fileID = unsafe base.loadUnaligned(fromByteOffset: cur, as: UInt64.self)
        cur += MemoryLayout<UInt64>.size

        let nameStartOffset = nameRefPos + Int(nameRef.attr_dataoffset)
        let nameMaxLen = Int(nameRef.attr_length)
        guard nameMaxLen > 0, nameStartOffset >= recStartOffset,
            nameStartOffset + nameMaxLen <= recEndOffset
        else { return (recEndOffset, .needsFallback) }
        let u8Name = unsafe base.advanced(by: nameStartOffset).assumingMemoryBound(to: UInt8.self)
        // `attr_length` includes the trailing NUL byte; locate actual NUL length safely.
        var nameLen = 0
        while nameLen < nameMaxLen && (unsafe u8Name[nameLen]) != 0 { nameLen += 1 }
        guard nameLen > 0, (unsafe u8Name[0]) != 0x2E else { return (recEndOffset, .skip) }  // dotfiles, `.`, `..`

        if objType == fsobj_type_t(VREG.rawValue) {
            guard unsafe hasAllowedExtension(u8Name, length: nameLen) else { return (recEndOffset, .skip) }
            guard (ret.fileattr & bulkRequiredFile) == bulkRequiredFile,
                cur + MemoryLayout<off_t>.size <= recEndOffset
            else { return (recEndOffset, .needsFallback) }
            let dataLen = unsafe base.loadUnaligned(fromByteOffset: cur, as: off_t.self)
            let name = unsafe String(
                decoding: UnsafeBufferPointer(start: u8Name, count: nameLen), as: UTF8.self)
            let relPath = folderName.map { "\($0)/\(name)" } ?? name
            foundOut = Found(
                relativePath: relPath, filename: name, folderName: folderName,
                meta: FoundMeta(
                    device: dev, inode: ino_t(fileID), size: dataLen, modified: mtime, changed: ctime))
            return (recEndOffset, .file(relativePath: relPath, filename: name))
        }
        if wantSubdirs && objType == fsobj_type_t(VDIR.rawValue) {
            let name = unsafe String(
                decoding: UnsafeBufferPointer(start: u8Name, count: nameLen), as: UTF8.self)
            return (recEndOffset, .subdir(name))
        }
        return (recEndOffset, .skip)
    }

    /// Enumerates one pinned directory FD via `getattrlistbulk` (fetching names, object types,
    /// device/inode/size/timestamps for ~500 entries per syscall without following symlinks),
    /// falling back to `fdopendir` + `fstatat(AT_SYMLINK_NOFOLLOW)` whenever `getattrlistbulk`
    /// is unsupported or returns an incomplete attribute set.
    private static func enumerateDirectory(
        fd: Int32, folderName: String?, collectSubdirs: inout [String], into found: inout [Found]
    ) throws(LibraryStoreError) {
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.commonattr =
            UInt32(bitPattern: Int32(bitPattern: UInt32(ATTR_CMN_RETURNED_ATTRS))) | bulkRequiredCommon
        al.fileattr = bulkRequiredFile

        var buf = [UInt8](repeating: 0, count: 65_536)
        let wantSubdirs = folderName == nil
        let initialFoundCount = found.count
        let initialSubdirsCount = collectSubdirs.count
        var unsupported = false

        while !unsupported {
            let count = buf.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return unsafe getattrlistbulk(fd, &al, base, raw.count, 0)
            }
            if count == 0 { break }
            if count < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == ENOTSUP || err == ENOSYS || err == EINVAL {
                    unsupported = true
                    break
                }
                throw .invalidRoot
            }
            buf.withUnsafeBytes { raw in
                var entryOffset = 0
                for _ in 0..<Int(count) {
                    var parsed: Found?
                    let (nextOffset, outcome) = unsafe parseBulkRecord(
                        in: raw, at: entryOffset, folderName: folderName, wantSubdirs: wantSubdirs,
                        foundOut: &parsed)
                    entryOffset = nextOffset
                    switch outcome {
                    case .file:
                        if let parsed { found.append(parsed) }
                    case .subdir(let name):
                        collectSubdirs.append(name)
                    case .skip:
                        break
                    case .needsFallback:
                        unsupported = true
                        return
                    }
                }
            }
        }

        if unsupported {
            found.removeSubrange(initialFoundCount...)
            collectSubdirs.removeSubrange(initialSubdirsCount...)
            try enumerateDirectoryFallback(
                fd: fd, folderName: folderName, collectSubdirs: &collectSubdirs, into: &found)
        }
    }

    static func enumerateDirectoryFallback(
        fd: Int32, folderName: String?, collectSubdirs: inout [String], into found: inout [Found]
    ) throws(LibraryStoreError) {
        let dupFD = dup(fd)
        guard dupFD >= 0 else { throw .invalidRoot }
        guard let dir = unsafe fdopendir(dupFD) else {
            close(dupFD)
            throw .invalidRoot
        }
        defer { unsafe closedir(dir) }
        unsafe rewinddir(dir)
        guard let dNameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else { throw .invalidRoot }
        let wantSubdirs = folderName == nil
        while let entry = unsafe readdir(dir) {
            let dType = unsafe entry.pointee.d_type
            if dType == UInt8(DT_LNK) { continue }
            let reclen = Int(unsafe entry.pointee.d_reclen)
            let nameLen = Int(unsafe entry.pointee.d_namlen)
            guard nameLen > 0, dNameOffset + nameLen <= reclen else { continue }
            // Read `d_name` in place strictly within `d_reclen`; copying `entry.pointee.d_name`
            // by value would read all 1,024 bytes past short variable-length `dirent` records.
            let namePtr = unsafe UnsafeRawPointer(entry).advanced(by: dNameOffset)
                .assumingMemoryBound(to: UInt8.self)
            guard (unsafe namePtr[0]) != 0x2E else { continue }
            if dType == UInt8(DT_REG), !(unsafe hasAllowedExtension(namePtr, length: nameLen)) { continue }
            let name = unsafe String(decoding: UnsafeBufferPointer(start: namePtr, count: nameLen), as: UTF8.self)
            var st = stat()
            guard unsafe fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFREG {
                guard
                    name.utf8.withContiguousStorageIfAvailable({
                        guard let p = $0.baseAddress else { return false }
                        return unsafe hasAllowedExtension(p, length: $0.count)
                    }) ?? Self.allowedExtensions.contains((name as NSString).pathExtension.lowercased())
                else { continue }
                found.append(
                    Found(
                        relativePath: folderName.map { "\($0)/\(name)" } ?? name, filename: name,
                        folderName: folderName, meta: FoundMeta(st)))
            } else if wantSubdirs && kind == S_IFDIR {
                collectSubdirs.append(name)
            }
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
