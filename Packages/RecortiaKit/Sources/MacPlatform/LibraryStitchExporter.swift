import CoreGraphics
import Darwin
import Domain
import Foundation
import Imaging

/// Errors from stitching multiple sanitized local library captures into one PNG sheet.
public enum LibraryStitchExportError: Error, Equatable, Sendable {
    case invalidCount
    case unsafePath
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

    public static func renderPNG(items: [LibraryItem], in root: URL) throws(LibraryStitchExportError) -> Data {
        guard (StitchLayout.minItems...StitchLayout.maxItems).contains(items.count) else { throw .invalidCount }

        let rootFD: Int32
        do throws(LibraryStoreError) {
            rootFD = try LibraryStore.openLibraryRoot(root)
        } catch {
            throw .unsafePath
        }
        defer { close(rootFD) }

        var sources: [Data] = []
        sources.reserveCapacity(items.count)
        var sizes: [PixelSize] = []
        sizes.reserveCapacity(items.count)
        var cumulativePixels = 0

        for item in items {
            let bytes: Data
            do throws(LibraryStoreError) {
                bytes = try LibraryStore.readBoundedLibraryFile(relativePath: item.relativePath, inRootFD: rootFD)
            } catch {
                throw .unsafePath
            }

            let size: PixelSize
            do throws(ImportError) {
                size = try ImageHeader.pixelSize(bytes)
            } catch {
                throw .unreadableItem
            }

            let (itemPixels, itemOverflow) = size.width.multipliedReportingOverflow(by: size.height)
            guard !itemOverflow else { throw .unreadableItem }
            let (nextTotal, totalOverflow) = cumulativePixels.addingReportingOverflow(itemPixels)
            guard !totalOverflow, nextTotal <= maxTotalSourcePixels else { throw .budgetExceeded }
            cumulativePixels = nextTotal
            sources.append(bytes)
            sizes.append(size)
        }

        var decodeFailed = false
        do {
            return try autoreleasepool {
                try StitchRenderer.renderPNG(sizes: sizes) { index throws(StitchRenderError) in
                    do throws(ImportError) {
                        return try ImageDecoder.decode(sources[index]).image
                    } catch {
                        decodeFailed = true
                        throw .renderFailed
                    }
                }
            }
        } catch let error as StitchRenderError {
            if decodeFailed { throw .unreadableItem }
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

    public static func export(items: [LibraryItem], in root: URL, to destination: URL) throws(LibraryStitchExportError)
    {
        guard destination.isFileURL else { throw .unsafePath }
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw .unsafePath }
        let pngData = try renderPNG(items: items, in: root)
        do throws(FileSystemFailure) {
            _ = try POSIXFileSystem().save(
                pngData, in: destination.deletingLastPathComponent(), overwrite: true
            ) { _ in [name] }
        } catch {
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
