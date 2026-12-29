import CoreGraphics
import Darwin
import Domain
import Foundation
import Imaging

import class PDFKit.PDFDocument

/// Errors from exporting sanitized local library captures as a multi-page PDF.
public enum LibraryPDFExportError: Error, Equatable, Sendable {
    /// The lease was revoked before the file was written.
    case canceled
    case emptySelection
    case tooManyPages(limit: Int)
    case unsafePath
    /// A file is not the one the list showed.
    case changed
    case unreadableItem
    case encodeFailed
    case leftover(name: String)
}

/// Renders selected sanitized local library captures (`ShareSnapshot` files on disk, ADR-015) into
/// a metadata-free multi-page PDF using Core Graphics directly.
///
/// Safety guarantees:
/// - Pins one `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` root descriptor across the entire export
///   (never resolving a symlinked root) and opens each library item relative to it via `openat`
///   + `fstat` (`S_IFREG`, size `<= ImportLimits.maxCompressedBytes`).
/// - Decodes every page through `ImageDecoder.decode` (enforcing `ImportLimits`).
/// - Caps page count (`maxPages`) and cumulative decoded pixels (`maxTotalPixels`) with per-page
///   `autoreleasepool` drainage to bound memory and runtime.
/// - Strips Quartz-injected `/Info` metadata (`/Producer`, `/CreationDate`, `/ModDate`) before
///   returning PDF bytes so exports contain zero metadata keys.
/// - Delegates file publication to `POSIXFileSystem.save` (see `FileSink.swift` for volume-specific
///   staging, `renameatx_np`/`renameat`, read-back, and `.leftover(name:)` reporting).
public enum LibraryPDFExporter {
    public static let maxPages = 100
    public static let maxTotalPixels = 200_000_000

    static func renderPDF(
        items: [LibraryItem], in root: URL, listedBy identities: LibraryStore.ScanIdentities? = nil
    ) throws(LibraryPDFExportError) -> Data {
        guard !items.isEmpty else { throw .emptySelection }
        guard items.count <= maxPages else { throw .tooManyPages(limit: maxPages) }

        let rootFD: Int32
        do throws(LibraryStoreError) {
            rootFD = try LibraryStore.openLibraryRoot(root)
        } catch {
            throw .unsafePath
        }
        defer { close(rootFD) }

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
            let pageError: LibraryPDFExportError? = autoreleasepool {
                let bytes: Data
                do throws(LibraryStoreError) {
                    bytes = try LibraryStore.readBoundedLibraryFile(item, inRootFD: rootFD, listedBy: identities)
                } catch {
                    return error == .changed ? .changed : .unsafePath
                }
                let decoded: DecodedImage
                do {
                    decoded = try ImageDecoder.decode(bytes)
                } catch {
                    return .unreadableItem
                }
                let (pagePixels, overflow) = decoded.image.width.multipliedReportingOverflow(by: decoded.image.height)
                guard !overflow else { return .unreadableItem }
                let (nextTotal, totalOverflow) = cumulativePixels.addingReportingOverflow(pagePixels)
                guard !totalOverflow, nextTotal <= maxTotalPixels else { return .encodeFailed }
                cumulativePixels = nextTotal

                let image = decoded.image
                var mediaBox = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let mediaBoxData = withUnsafeBytes(of: &mediaBox) { unsafe Data($0) } as CFData
                let pageInfo: [CFString: Any] = [
                    kCGPDFContextMediaBox: mediaBoxData
                ]
                context.beginPDFPage(pageInfo as CFDictionary)
                context.draw(image, in: mediaBox)
                context.endPDFPage()
                return nil
            }
            if let pageError { throw pageError }
        }

        context.closePDF()
        guard output.length > 0 else { throw .encodeFailed }
        return try stripMetadata(from: output as Data)
    }

    /// Renders `items` to a metadata-free multi-page PDF and writes it to `destination` via
    /// `POSIXFileSystem.save` (matching `FileSink`'s volume-aware staging, symlink refusal, and
    /// `.leftover(name:)` reporting).
    package static func export(
        items: [LibraryItem], in root: URL, listedBy identities: LibraryStore.ScanIdentities? = nil,
        to destination: URL, lease: ExportLease = ExportLease()
    ) throws(LibraryPDFExportError) {
        guard destination.isFileURL else { throw .unsafePath }
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw .unsafePath }
        let pdfData = try renderPDF(items: items, in: root, listedBy: identities)
        // A lock or sleep during the render takes the permission back.
        let written = lease.whileValid {
            Result { () throws(FileSystemFailure) in
                try POSIXFileSystem().save(
                    pdfData, in: destination.deletingLastPathComponent(), overwrite: true
                ) { _ in [name] }
            }
        }
        guard let written else { throw .canceled }
        if case .failure(let error) = written {
            if let leftover = error.leftover {
                throw .leftover(name: leftover)
            }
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
}
