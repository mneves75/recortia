import CoreGraphics
import Darwin
import Domain
import Foundation
import Imaging

/// Errors from stitching multiple sanitized local library captures into one PNG sheet.
public enum LibraryStitchExportError: Error, Equatable, Sendable {
    /// The lease was revoked before the file was written.
    case canceled
    case invalidCount
    case unsafePath
    /// A file is not the one the list showed.
    case changed
    case unreadableItem
    case budgetExceeded
    case encodeFailed
    case leftover(name: String)
}

/// Composes `2...12` sanitized local library captures (`ShareSnapshot` files, ADR-015) into one
/// metadata-free PNG sheet with numbered badges.
///
/// Safety guarantees (matching `LibraryPDFExporter` / `SEC-43`):
/// - Pins one `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` root descriptor across all reads and opens each
///   item relative to it via `openat` + `fstat`.
/// - Decodes every capture inside `autoreleasepool` through `ImageDecoder.decode` with a bounded
///   cumulative decoded pixel ceiling.
/// - Renders through `StitchRenderer` (`ExportEncoder`) so the output PNG contains zero ancillary
///   metadata chunks and publishes via `POSIXFileSystem.save`.
public enum LibraryStitchExporter {
    public static let maxTotalSourcePixels = 160_000_000

    static func renderPNG(
        items: [LibraryItem], in root: URL, listedBy identities: LibraryStore.ScanIdentities? = nil
    ) throws(LibraryStitchExportError) -> Data {
        guard (StitchLayout.minItems...StitchLayout.maxItems).contains(items.count) else { throw .invalidCount }

        let rootFD: Int32
        do throws(LibraryStoreError) {
            rootFD = try LibraryStore.openLibraryRoot(root)
        } catch {
            throw .unsafePath
        }
        defer { close(rootFD) }

        var images: [CGImage] = []
        images.reserveCapacity(items.count)
        var cumulativePixels = 0

        for item in items {
            let bytes: Data
            do throws(LibraryStoreError) {
                bytes = try LibraryStore.readBoundedLibraryFile(item, inRootFD: rootFD, listedBy: identities)
            } catch {
                throw error == .changed ? .changed : .unsafePath
            }

            let decoded: DecodedImage
            do {
                decoded = try autoreleasepool {
                    try ImageDecoder.decode(bytes)
                }
            } catch {
                throw .unreadableItem
            }

            let (itemPixels, itemOverflow) = decoded.image.width.multipliedReportingOverflow(by: decoded.image.height)
            guard !itemOverflow else { throw .unreadableItem }
            let (nextTotal, totalOverflow) = cumulativePixels.addingReportingOverflow(itemPixels)
            guard !totalOverflow, nextTotal <= maxTotalSourcePixels else { throw .budgetExceeded }
            cumulativePixels = nextTotal
            images.append(decoded.image)
        }

        do {
            return try autoreleasepool {
                try StitchRenderer.renderPNG(images: images)
            }
        } catch let error as StitchRenderError {
            switch error {
            case .layout(.invalidCount): throw .invalidCount
            case .layout(.invalidSize): throw .unreadableItem
            case .layout(.budgetExceeded): throw .budgetExceeded
            case .renderFailed, .encodeFailed: throw .encodeFailed
            }
        } catch {
            throw .encodeFailed
        }
    }

    package static func export(
        items: [LibraryItem], in root: URL, listedBy identities: LibraryStore.ScanIdentities? = nil,
        to destination: URL, lease: ExportLease = ExportLease()
    ) throws(LibraryStitchExportError) {
        guard destination.isFileURL else { throw .unsafePath }
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw .unsafePath }
        let pngData = try renderPNG(items: items, in: root, listedBy: identities)
        // A lock or sleep during the render takes the permission back.
        let written = lease.whileValid {
            Result { () throws(FileSystemFailure) in
                try POSIXFileSystem().save(
                    pngData, in: destination.deletingLastPathComponent(), overwrite: true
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
}
