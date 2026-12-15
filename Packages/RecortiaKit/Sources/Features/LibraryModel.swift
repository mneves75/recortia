import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Observation

/// Localized error notices emitted by `LibraryModel`.
public enum LibraryErrorNotice: Equatable, Sendable {
    case readFolderFailed
    case trashFailed
    case restoreFailed
    case pdfTooManyPages(limit: Int)
    case pdfLeftover(name: String)
    case pdfExportFailed
    case stitchInvalidCount
    case stitchBudgetExceeded
    case stitchLeftover(name: String)
    case stitchFailed
}

/// Manages the opt-in sanitized local capture library UI state (ADR-015).
@MainActor
@Observable
public final class LibraryModel {
    public private(set) var rootURL: URL?
    public private(set) var items: [LibraryItem] = [] {
        didSet {
            reconcileThumbnails()
            rebuildSidebar()
            filterItems()
        }
    }
    public var selectedFolder: String? {
        didSet { if oldValue != selectedFolder { filterItems() } }
    }
    public var searchQuery: String = "" {
        didSet { if oldValue != searchQuery { filterItems() } }
    }
    public var viewMode: LibraryViewMode = .grid
    public var selection: Set<UUID> = [] {
        didSet { updateTargets() }
    }
    public private(set) var undoStack: [[LibraryTrashUndoRecord]] = []
    public private(set) var lastError: LibraryErrorNotice?

    @ObservationIgnored private let store = LibraryStore()
    @ObservationIgnored private var identities = LibraryStore.ScanIdentities()
    @ObservationIgnored private var rootIdentity: LibraryStore.RootIdentity?
    private static let maxUndoBatches = 20

    public init() {}

    public private(set) var folders: [LibraryFolderSummary] = []
    public private(set) var unfiledCount = 0
    public private(set) var filteredItems: [LibraryItem] = []
    public private(set) var selectedItems: [LibraryItem] = []

    private func rebuildSidebar() {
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
        unfiledCount = items.count - grouped.values.reduce(0) { $0 + $1.count }
        folders = grouped.map { LibraryFolderSummary(name: $0.key, count: $0.value.count, latestDate: $0.value.latest) }
            .sorted { $0.latestDate == $1.latestDate ? $0.name < $1.name : $0.latestDate > $1.latestDate }
    }

    private func filterItems() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = selectedFolder
        if folder == nil && query.isEmpty {
            filteredItems = items
        } else {
            filteredItems = items.filter { item in
                if let folder, (item.folderName ?? "") != folder { return false }
                return query.isEmpty || item.filename.localizedCaseInsensitiveContains(query)
                    || item.folderName?.localizedCaseInsensitiveContains(query) == true
            }
        }
        updateTargets()
    }

    // Hidden selections survive a filter change but must never enter an action.
    private func updateTargets() {
        let ids = selection
        selectedItems = ids.isEmpty ? [] : filteredItems.filter { ids.contains($0.id) }
    }

    public var canUndoTrash: Bool { !undoStack.isEmpty }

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
            if !selection.isEmpty {
                selection.formIntersection(items.lazy.map(\.id))
            }
            lastError = nil
        } catch {
            identities = .init()
            items = []
            selection = []
            lastError = .readFolderFailed
        }
    }

    // A row ID survives only consecutive scans of the same unchanged file (ADR-015).
    private enum Thumbnail {
        case loading(Task<CGImage?, Never>)
        case ready(CGImage)
    }

    @ObservationIgnored private var rows: [UUID: LibraryItem] = [:]
    @ObservationIgnored private var thumbnails: [UUID: Thumbnail] = [:]
    @ObservationIgnored private var readyOrder: [UUID] = []
    private static let thumbnailLimit = 48

    private func reconcileThumbnails() {
        rows = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        readyOrder.removeAll { rows[$0] == nil }
        thumbnails = thumbnails.filter { id, state in
            guard rows[id] == nil else { return true }
            if case .loading(let task) = state { task.cancel() }
            return false
        }
    }

    public func loadThumbnail(for item: LibraryItem, in root: URL) async -> CGImage? {
        let id = item.id
        guard !Task.isCancelled, root == rootURL, rows[id] == item else { return nil }
        switch thumbnails[id] {
        case .ready(let image):
            return image
        case .loading(let task):
            let result = await task.value
            return rows[id] == nil || Task.isCancelled ? nil : result
        case nil:
            let task = Task.detached(priority: .userInitiated) { [store] in
                Task.isCancelled ? nil : store.loadThumbnail(for: item, in: root)
            }
            thumbnails[id] = .loading(task)
            let result = await task.value
            guard rows[id] != nil else { return nil }
            guard let result else {
                thumbnails[id] = nil
                return nil
            }
            if readyOrder.count == Self.thumbnailLimit {
                thumbnails[readyOrder.removeFirst()] = nil
            }
            readyOrder.append(id)
            thumbnails[id] = .ready(result)
            return Task.isCancelled ? nil : result
        }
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
            let outcome = try store.trash(targets, in: root)
            if !outcome.records.isEmpty {
                undoStack.append(outcome.records)
                if undoStack.count > Self.maxUndoBatches { undoStack.removeFirst() }
                reload(root: root)
            } else if outcome.error == nil {
                reload(root: root)
            }
            if outcome.error != nil {
                lastError = .trashFailed
            }
        } catch {
            lastError = .trashFailed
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
            lastError = .restoreFailed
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
                lastError = .pdfTooManyPages(limit: limit)
            case .leftover(let name):
                lastError = .pdfLeftover(name: name)
            default:
                lastError = .pdfExportFailed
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
            lastError = .stitchInvalidCount
            return false
        }
        let error: LibraryStitchExportError? = await Self.stitchOffMain(targets, in: root, to: destination)
        if let error {
            switch error {
            case .invalidCount:
                lastError = .stitchInvalidCount
            case .budgetExceeded:
                lastError = .stitchBudgetExceeded
            case .leftover(let name):
                lastError = .stitchLeftover(name: name)
            default:
                lastError = .stitchFailed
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
