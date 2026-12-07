import CoreGraphics
import Darwin
import Domain
import Foundation
import Imaging

/// Errors from exporting sanitized local library captures as a multi-page PDF.
public enum LibraryPDFExportError: Error, Equatable, Sendable {
    case emptySelection
    case tooManyPages(limit: Int)
    case unsafePath
    case unreadableItem
    case encodeFailed
}

/// Renders selected sanitized local library captures (`ShareSnapshot` files on disk, ADR-015) into
/// a metadata-free multi-page PDF using Core Graphics directly.
///
/// Safety guarantees:
/// - Opens every library item with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` and checks `fstat` (`S_IFREG`,
///   size `<= ImportLimits.maxInputBytes`) so symlinks, FIFOs, and oversized files are refused.
/// - Decodes every page through `ImageDecoder.decode` (enforcing `ImportLimits`).
/// - Caps page count at `maxPages` to bound memory and runtime.
/// - Writes zero PDF metadata keys (no author, creator, title, or timestamps).
public enum LibraryPDFExporter {
    public static let maxPages = 100

    public static func renderPDF(items: [LibraryItem], in root: URL) throws(LibraryPDFExportError) -> Data {
        guard !items.isEmpty else { throw .emptySelection }
        guard items.count <= maxPages else { throw .tooManyPages(limit: maxPages) }

        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard isRealDirectory(canonicalRoot) else { throw .unsafePath }

        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else { throw .encodeFailed }
        var defaultBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard
            let context = withUnsafePointer(
                to: &defaultBox,
                { boxPtr in
                    unsafe CGContext(consumer: consumer, mediaBox: boxPtr, nil)
                })
        else { throw .encodeFailed }

        for item in items {
            let bytes = try readBoundedLibraryFile(item: item, root: canonicalRoot)
            let decoded: DecodedImage
            do {
                decoded = try ImageDecoder.decode(bytes)
            } catch {
                throw .unreadableItem
            }
            let image = decoded.image
            let pageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: pageRect
            ]
            context.beginPDFPage(pageInfo as CFDictionary)
            context.draw(image, in: pageRect)
            context.endPDFPage()
        }

        context.closePDF()
        guard output.length > 0 else { throw .encodeFailed }
        return output as Data
    }

    /// Renders `items` to a metadata-free multi-page PDF and writes it atomically to `destination`,
    /// refusing symlink destinations (`O_NOFOLLOW`) and cleaning up the staged temp file on failure.
    public static func export(items: [LibraryItem], in root: URL, to destination: URL) throws(LibraryPDFExportError) {
        let pdfData = try renderPDF(items: items, in: root)
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard isRealDirectory(parent) else { throw .unsafePath }
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw .unsafePath }
        let finalURL = parent.appendingPathComponent(name)

        // Refuse overwriting a symlink at destination.
        var existingStat = stat()
        if unsafe lstat(finalURL.path(percentEncoded: false), &existingStat) == 0,
            (existingStat.st_mode & S_IFMT) == S_IFLNK
        {
            throw .unsafePath
        }

        let stageName = ".recortia-pdf-\(UUID().uuidString).tmp"
        let stageURL = parent.appendingPathComponent(stageName)
        let stagePath = stageURL.path(percentEncoded: false)
        let fd = unsafe open(stagePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw .encodeFailed }
        var staged = true
        defer {
            if staged { _ = unsafe unlink(stagePath) }
        }
        let wrote = unsafe pdfData.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = unsafe Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return fsync(fd) == 0
        }
        let closed = close(fd) == 0
        guard wrote && closed else { throw .encodeFailed }
        guard unsafe rename(stagePath, finalURL.path(percentEncoded: false)) == 0 else { throw .encodeFailed }
        staged = false
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        let fd = unsafe open(url.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private static func readBoundedLibraryFile(item: LibraryItem, root: URL) throws(LibraryPDFExportError) -> Data {
        let components = item.relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty, components.count <= 2,
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix(".") })
        else { throw .unsafePath }

        var url = root
        for (idx, component) in components.enumerated() {
            url.appendPathComponent(component, isDirectory: idx < components.count - 1)
            if idx < components.count - 1 {
                guard isRealDirectory(url) else { throw .unsafePath }
            }
        }
        let fd = unsafe open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw .unsafePath }
        defer { close(fd) }

        var st = stat()
        guard unsafe fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw .unsafePath }
        guard st.st_size > 0, st.st_size <= Int64(ImportLimits.maxCompressedBytes) else { throw .unreadableItem }

        let targetCount = Int(st.st_size)
        var data = Data(count: targetCount)
        let readOK = unsafe data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < targetCount {
                let n = unsafe Darwin.read(fd, base.advanced(by: offset), targetCount - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            var extra: UInt8 = 0
            let tail = unsafe Darwin.read(fd, &extra, 1)
            return tail == 0
        }
        guard readOK else { throw .unreadableItem }
        return data
    }
}
