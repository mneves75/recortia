import CoreGraphics
import Darwin
import Domain
import Foundation
import Imaging

import class PDFKit.PDFDocument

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
/// - Opens every library item via `LibraryStore.readBoundedLibraryFile` using pinned
///   `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` descriptors and `openat` + `fstat` (`S_IFREG`,
///   size `<= ImportLimits.maxCompressedBytes`) so symlinks, FIFOs, and oversized files are refused.
/// - Decodes every page through `ImageDecoder.decode` (enforcing `ImportLimits`).
/// - Caps page count (`maxPages`) and cumulative decoded pixels (`maxTotalPixels`) with per-page
///   `autoreleasepool` drainage to bound memory and runtime.
/// - Strips Quartz-injected `/Info` metadata (`/Producer`, `/CreationDate`, `/ModDate`) before
///   returning PDF bytes so exports contain zero metadata keys.
/// - Writes to disk via `POSIXFileSystem.save` (pinned dirfd, private `0700` ACL-cleared stage,
///   `FileIdentity` checks, `renameatx_np`, and non-owner volume read-back).
public enum LibraryPDFExporter {
    public static let maxPages = 100
    public static let maxTotalPixels = 200_000_000

    public static func renderPDF(items: [LibraryItem], in root: URL) throws(LibraryPDFExportError) -> Data {
        guard !items.isEmpty else { throw .emptySelection }
        guard items.count <= maxPages else { throw .tooManyPages(limit: maxPages) }
        guard root.isFileURL else { throw .unsafePath }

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

        var cumulativePixels = 0
        for item in items {
            let bytes = try readBoundedLibraryFile(item: item, root: canonicalRoot)
            let decoded: DecodedImage
            do {
                decoded = try ImageDecoder.decode(bytes)
            } catch {
                throw .unreadableItem
            }
            let (pagePixels, overflow) = decoded.image.width.multipliedReportingOverflow(by: decoded.image.height)
            guard !overflow else { throw .unreadableItem }
            let (nextTotal, totalOverflow) = cumulativePixels.addingReportingOverflow(pagePixels)
            guard !totalOverflow, nextTotal <= maxTotalPixels else { throw .encodeFailed }
            cumulativePixels = nextTotal

            autoreleasepool {
                let image = decoded.image
                let pageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let pageInfo: [CFString: Any] = [
                    kCGPDFContextMediaBox: pageRect
                ]
                context.beginPDFPage(pageInfo as CFDictionary)
                context.draw(image, in: pageRect)
                context.endPDFPage()
            }
        }

        context.closePDF()
        guard output.length > 0 else { throw .encodeFailed }
        return try stripMetadata(from: output as Data)
    }

    /// Renders `items` to a metadata-free multi-page PDF and writes it atomically to `destination`
    /// via `POSIXFileSystem.save` (pinned parent dirfd, `0700` ACL-cleared stage, symlink refusal,
    /// `renameatx_np`, and non-owner volume read-back).
    public static func export(items: [LibraryItem], in root: URL, to destination: URL) throws(LibraryPDFExportError) {
        guard destination.isFileURL else { throw .unsafePath }
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw .unsafePath }
        let pdfData = try renderPDF(items: items, in: root)
        do throws(FileSystemFailure) {
            _ = try POSIXFileSystem().save(
                pdfData, in: destination.deletingLastPathComponent(), overwrite: true
            ) { _ in [name] }
        } catch {
            if error.code == EPERM || error.code == ELOOP || error.code == ENOTDIR || error.code == EACCES {
                throw .unsafePath
            }
            throw .encodeFailed
        }
    }

    private static func stripMetadata(from rawPDF: Data) throws(LibraryPDFExportError) -> Data {
        guard let document = PDFDocument(data: rawPDF) else { throw .encodeFailed }
        document.documentAttributes = [:]
        guard let cleanData = document.dataRepresentation(), !cleanData.isEmpty else { throw .encodeFailed }
        return cleanData
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        let fd = unsafe open(
            url.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private static func readBoundedLibraryFile(item: LibraryItem, root: URL) throws(LibraryPDFExportError) -> Data {
        do throws(LibraryStoreError) {
            return try LibraryStore.readBoundedLibraryFile(relativePath: item.relativePath, in: root)
        } catch {
            throw .unsafePath
        }
    }
}
