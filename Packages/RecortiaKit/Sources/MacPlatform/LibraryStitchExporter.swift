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

    fileprivate static func readFailure(_ error: LibraryStoreError) -> Self {
        error == .changed ? .changed : .unsafePath
    }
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
    private struct PinnedSource {
        let fd: Int32
        let canonicalSize: PixelSize
        let stamp: LibraryStore.PinnedFileStamp
    }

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

        var pinned: [PinnedSource] = []
        pinned.reserveCapacity(items.count)
        defer { for source in pinned { close(source.fd) } }
        var cumulativePixels = 0

        for item in items {
            let fd: Int32
            do throws(LibraryStoreError) {
                fd = try LibraryStore.openPinnedLibraryFile(item, inRootFD: rootFD, listedBy: identities)
            } catch {
                throw .readFailure(error)
            }
            let sizeResult: Result<(PixelSize, LibraryStore.PinnedFileStamp), LibraryStitchExportError> =
                autoreleasepool {
                    let read: (data: Data, stamp: LibraryStore.PinnedFileStamp)
                    do throws(LibraryStoreError) {
                        read = try LibraryStore.readPinnedLibraryFileWithStamp(fd)
                    } catch {
                        return .failure(.readFailure(error))
                    }
                    do throws(ImportError) {
                        return .success((try ImageHeader.canonicalPixelSize(read.data), read.stamp))
                    } catch {
                        return .failure(.unreadableItem)
                    }
                }
            let size: PixelSize
            let stamp: LibraryStore.PinnedFileStamp
            switch sizeResult {
            case .success(let value):
                (size, stamp) = value
            case .failure(let error):
                close(fd)
                throw error
            }

            let (itemPixels, itemOverflow) = size.width.multipliedReportingOverflow(by: size.height)
            guard !itemOverflow else {
                close(fd)
                throw .unreadableItem
            }
            let (nextTotal, totalOverflow) = cumulativePixels.addingReportingOverflow(itemPixels)
            guard !totalOverflow, nextTotal <= maxTotalSourcePixels else {
                close(fd)
                throw .budgetExceeded
            }
            cumulativePixels = nextTotal
            pinned.append(PinnedSource(fd: fd, canonicalSize: size, stamp: stamp))
        }

        var loadError: LibraryStitchExportError?
        do {
            return try autoreleasepool {
                try StitchRenderer.renderPNG(sizes: pinned.map(\.canonicalSize)) { index throws(StitchRenderError) in
                    let bytes: Data
                    do throws(LibraryStoreError) {
                        bytes = try LibraryStore.readPinnedLibraryFileWithStamp(
                            pinned[index].fd, expectedStamp: pinned[index].stamp
                        ).data
                    } catch {
                        loadError = .readFailure(error)
                        throw .renderFailed
                    }
                    do throws(ImportError) {
                        return try ImageDecoder.decode(bytes).image
                    } catch {
                        loadError = .unreadableItem
                        throw .renderFailed
                    }
                }
            }
        } catch let error as StitchRenderError {
            if let loadError { throw loadError }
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
