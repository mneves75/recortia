import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Observation

/// Manages the opt-in sanitized local capture library UI state (ADR-015).
@MainActor
@Observable
public final class LibraryModel {
    public private(set) var rootURL: URL?
    public private(set) var items: [LibraryItem] = []
    public var selectedFolder: String? = nil
    public var searchQuery: String = ""
    public var viewMode: LibraryViewMode = .grid
    public var selection: Set<UUID> = []
    public private(set) var undoStack: [[LibraryTrashUndoRecord]] = []
    public private(set) var lastError: String?

    @ObservationIgnored private let store = LibraryStore()
    @ObservationIgnored private var identities = LibraryStore.ScanIdentities()
    @ObservationIgnored private var rootIdentity: LibraryStore.RootIdentity?
    private static let maxUndoBatches = 20

    public init() {}

    public var folders: [LibraryFolderSummary] {
        var grouped: [String: (count: Int, latest: Date)] = [:]
        for item in items {
            let key = item.folderName ?? ""
            guard !key.isEmpty else { continue }
            if let existing = grouped[key] {
                grouped[key] = (existing.count + 1, max(existing.latest, item.createdAt))
            } else {
                grouped[key] = (1, item.createdAt)
            }
        }
        return grouped.map { LibraryFolderSummary(name: $0.key, count: $0.value.count, latestDate: $0.value.latest) }
            .sorted { $0.latestDate > $1.latestDate }
    }

    public var filteredItems: [LibraryItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            if let folder = selectedFolder {
                if folder.isEmpty {
                    guard item.folderName == nil else { return false }
                } else {
                    guard item.folderName == folder else { return false }
                }
            }
            guard !query.isEmpty else { return true }
            if item.filename.localizedCaseInsensitiveContains(query) { return true }
            if let folderName = item.folderName, folderName.localizedCaseInsensitiveContains(query) { return true }
            return false
        }
    }

    public var canUndoTrash: Bool { !undoStack.isEmpty }

    public var selectedItems: [LibraryItem] {
        filteredItems.filter { selection.contains($0.id) }
    }

    public var canStitchSelection: Bool {
        (StitchLayout.minItems...StitchLayout.maxItems).contains(selectedItems.count)
    }

    public func toggleSelection(_ id: UUID, extending: Bool) {
        if extending {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else if selection == [id] {
            selection.removeAll()
        } else {
            selection = [id]
        }
    }

    public func reload(root: URL?) {
        let identity = root.flatMap { store.rootIdentity(at: $0) }
        if rootURL != root || (identity != nil && identity != rootIdentity) {
            rootURL = root
            rootIdentity = identity
            identities = .init()
            undoStack.removeAll()
            selection.removeAll()
            selectedFolder = nil
            searchQuery = ""
        }
        guard let root else {
            items = []
            selection = []
            lastError = nil
            return
        }
        do {
            items = try store.scan(root: root, identities: &identities)
            let validIDs = Set(items.map(\.id))
            selection = selection.intersection(validIDs)
            lastError = nil
        } catch {
            identities = .init()
            items = []
            selection = []
            lastError = "Could not read the library folder."
        }
    }

    @concurrent
    public func loadThumbnail(for item: LibraryItem, in root: URL) async -> CGImage? {
        store.loadThumbnail(for: item, in: root)
    }

    // A disconnected volume can return at the same path. Retry only on the original folder.
    private func isCurrentFolder(_ root: URL) -> Bool {
        guard root == rootURL else { return false }
        guard let identity = store.rootIdentity(at: root), identity == rootIdentity else {
            reload(root: root)
            return false
        }
        return true
    }

    public func trashItems(_ targets: [LibraryItem], in root: URL) {
        guard !targets.isEmpty, isCurrentFolder(root) else { return }
        do {
            let records = try store.trash(targets, in: root)
            if !records.isEmpty {
                undoStack.append(records)
                if undoStack.count > Self.maxUndoBatches { undoStack.removeFirst() }
            }
            reload(root: root)
        } catch {
            lastError = "Could not move selected captures to the Trash."
        }
    }

    public func trashOlderThan(_ age: LibraryCleanupAge, in root: URL, now: Date = Date()) {
        let aged = LibraryStore.itemsOlderThan(age, from: items, now: now)
        trashItems(aged, in: root)
    }

    public func undoLastTrash(in root: URL) {
        guard let batch = undoStack.last, isCurrentFolder(root) else { return }
        do {
            _ = try store.restore(batch, in: root)
            undoStack.removeLast()
            reload(root: root)
        } catch {
            lastError = "Could not restore items from the Trash."
        }
    }

    public func fileURL(for item: LibraryItem, in root: URL) -> URL {
        item.relativePath.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    public func exportPDF(_ targets: [LibraryItem], in root: URL, to destination: URL) async -> Bool {
        guard !targets.isEmpty else { return false }
        let error: LibraryPDFExportError? = await Self.exportPDFOffMain(targets, in: root, to: destination)
        if let error {
            switch error {
            case .tooManyPages(let limit):
                lastError = "PDF export supports up to \(limit) captures at once."
            case .leftover(let name):
                lastError = "Could not finish exporting the PDF; an incomplete file (\(name)) may remain."
            default:
                lastError = "Could not export the selected captures as PDF."
            }
            return false
        }
        lastError = nil
        return true
    }

    @concurrent
    private static func exportPDFOffMain(
        _ targets: [LibraryItem], in root: URL, to destination: URL
    ) async -> LibraryPDFExportError? {
        do throws(LibraryPDFExportError) {
            try LibraryPDFExporter.export(items: targets, in: root, to: destination)
            return nil
        } catch {
            return error
        }
    }

    public func stitchSelected(_ targets: [LibraryItem], in root: URL, to destination: URL) async -> Bool {
        guard (StitchLayout.minItems...StitchLayout.maxItems).contains(targets.count) else {
            lastError = "Select 2 to 12 captures to stitch together."
            return false
        }
        let error: LibraryStitchExportError? = await Self.stitchOffMain(targets, in: root, to: destination)
        if let error {
            switch error {
            case .invalidCount:
                lastError = "Select 2 to 12 captures to stitch together."
            case .budgetExceeded:
                lastError = "Selected captures are too large to stitch into one image."
            case .leftover(let name):
                lastError = "Could not finish saving the stitched image; an incomplete file (\(name)) may remain."
            default:
                lastError = "Could not stitch the selected captures."
            }
            return false
        }
        lastError = nil
        return true
    }

    @concurrent
    private static func stitchOffMain(
        _ targets: [LibraryItem], in root: URL, to destination: URL
    ) async -> LibraryStitchExportError? {
        do throws(LibraryStitchExportError) {
            try LibraryStitchExporter.export(items: targets, in: root, to: destination)
            return nil
        } catch {
            return error
        }
    }
}
