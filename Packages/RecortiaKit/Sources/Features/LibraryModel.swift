import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Observation

/// Localized error notices emitted by `LibraryModel`.
public enum LibraryErrorNotice: Equatable, Sendable {
    case readFolderFailed
    case trashFailed
    /// Files changed since they were listed; the list was read again and nothing was done to them.
    case filesChanged
    case restoreFailed
    /// Another file now has the name of a capture in the Trash. Undo still holds it.
    case restoreNameTaken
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
        if rootURL != root || (identity != nil && identity != rootIdentity) { adopt(root, identity) }
        if let root { apply(Self.scan(root, identities: identities)) }
    }

    /// Starts over on `root` with nothing listed: rows, selection and Undo belong to the old folder.
    private func adopt(_ root: URL?, _ identity: LibraryStore.RootIdentity?) {
        revision += 1
        rootURL = root
        rootIdentity = identity
        identities = .init()
        undoStack.removeAll()
        selection.removeAll()
        selectedFolder = nil
        searchQuery = ""
        items = []
        lastError = nil
    }

    /// Writes `snapshot` into `root` and lists it, with the file work off the main actor so a
    /// capture never waits for the disk (ADR-015). Throws why the capture was not written.
    public func archive(
        _ snapshot: ShareSnapshot, in root: URL, appName: String?, organizeByApp: Bool,
        lease: ExportLease = ExportLease()
    ) async throws(LibraryStoreError) {
        if rootURL != root { adopt(root, store.rootIdentity(at: root)) }
        let saved = await Self.saveOffMain(
            snapshot, in: root, appName: appName, organizeByApp: organizeByApp, lease: lease)
        // A folder chosen during the write lists its own files.
        while rootURL == root {
            let started = revision
            let result = await Self.scanOffMain(root, identities: identities)
            guard revision == started else { continue }
            if let result, result.root != rootIdentity {
                adopt(root, result.root)
                continue
            }
            apply(result)
            break
        }
        _ = try saved.get()
    }

    /// Counts applied listings. A scan that started before the current one is stale: applying it
    /// could bring back a trashed row or replace the identity of an unchanged file
    /// (`LibraryArchive.tla`).
    @ObservationIgnored private var revision = 0

    private typealias Scan = (root: LibraryStore.RootIdentity?, items: [LibraryItem], next: LibraryStore.ScanIdentities)

    private func apply(_ scan: Scan?) {
        revision += 1
        identities = scan?.next ?? .init()
        items = scan?.items ?? []
        if !selection.isEmpty { selection.formIntersection(items.lazy.map(\.id)) }
        lastError = scan == nil ? .readFolderFailed : nil
    }

    private nonisolated static func scan(_ root: URL, identities: LibraryStore.ScanIdentities) -> Scan? {
        let store = LibraryStore()
        let identity = store.rootIdentity(at: root)
        var next = identities
        guard let items = try? store.scan(root: root, identities: &next) else { return nil }
        return (identity, items, next)
    }

    @concurrent
    private static func scanOffMain(_ root: URL, identities: LibraryStore.ScanIdentities) async -> Scan? {
        scan(root, identities: identities)
    }

    @concurrent
    private static func saveOffMain(
        _ snapshot: ShareSnapshot, in root: URL, appName: String?, organizeByApp: Bool, lease: ExportLease
    ) async -> Result<LibraryItem, LibraryStoreError> {
        do throws(LibraryStoreError) {
            return .success(
                try LibraryStore().save(
                    snapshot, in: root, appName: appName, organizeByApp: organizeByApp, lease: lease))
        } catch .writeFailed(.leftover(let name)) {
            return .failure(.writeFailed(.leftover(name: name)))
        } catch {
            // Judged at the failure: a lock while the folder is listed afterwards cannot hide it.
            return .failure(lease.isRevoked ? .canceled : error)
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
            let outcome = try store.trash(targets, in: root, listedBy: identities)
            if !outcome.records.isEmpty {
                undoStack.append(outcome.records)
                if undoStack.count > Self.maxUndoBatches { undoStack.removeFirst() }
            }
            reload(root: root)
            if let error = outcome.error { lastError = error == .changed ? .filesChanged : .trashFailed }
        } catch {
            lastError = .trashFailed
        }
    }

    /// Only what the filter shows: a hidden row never enters an action.
    public func trashOlderThan(_ age: LibraryCleanupAge, in root: URL, now: Date = Date()) {
        let aged = LibraryStore.itemsOlderThan(age, from: filteredItems, now: now)
        trashItems(aged, in: root)
    }

    public func undoLastTrash(in root: URL) {
        guard let batch = undoStack.last, isCurrentFolder(root) else { return }
        do {
            let blocked = try store.restore(batch, in: root)
            undoStack.removeLast()
            if !blocked.isEmpty { undoStack.append(blocked) }
            reload(root: root)
            if !blocked.isEmpty { lastError = .restoreNameTaken }
        } catch {
            reload(root: root)
            lastError = .restoreFailed
        }
    }

    public func fileURL(for item: LibraryItem, in root: URL) -> URL {
        item.relativePath.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    // MARK: PDF and Stitch

    /// Permission for each running export to still write its file.
    private var exports: [ExportLease] = []

    /// A PDF or a stitched image is being made.
    public var isExporting: Bool { !exports.isEmpty }

    /// The screen locked or the Mac is going to sleep: an export that is not writing yet writes nothing.
    public func cancelExports() {
        for lease in exports { lease.revoke() }
    }

    public func exportPDF(_ targets: [LibraryItem], in root: URL, to destination: URL) async -> Bool {
        guard !targets.isEmpty else { return false }
        return await export { listed, lease throws(LibraryPDFExportError) in
            try LibraryPDFExporter.export(items: targets, in: root, listedBy: listed, to: destination, lease: lease)
        } describe: { error in
            switch error {
            case .canceled: nil
            case .changed: .filesChanged
            case .tooManyPages(let limit): .pdfTooManyPages(limit: limit)
            case .leftover(let name): .pdfLeftover(name: name)
            default: .pdfExportFailed
            }
        }
    }

    public func stitchSelected(_ targets: [LibraryItem], in root: URL, to destination: URL) async -> Bool {
        guard (StitchLayout.minItems...StitchLayout.maxItems).contains(targets.count) else {
            lastError = .stitchInvalidCount
            return false
        }
        return await export { listed, lease throws(LibraryStitchExportError) in
            try LibraryStitchExporter.export(items: targets, in: root, listedBy: listed, to: destination, lease: lease)
        } describe: { error in
            switch error {
            case .canceled: nil
            case .changed: .filesChanged
            case .invalidCount: .stitchInvalidCount
            case .budgetExceeded: .stitchBudgetExceeded
            case .leftover(let name): .stitchLeftover(name: name)
            default: .stitchFailed
            }
        }
    }

    /// Runs `write` off the main actor. `describe` returns nil for an export that was stopped.
    private func export<Failure: Error>(
        writing write: @escaping @Sendable (LibraryStore.ScanIdentities, ExportLease) throws(Failure) -> Void,
        describe: (Failure) -> LibraryErrorNotice?
    ) async -> Bool {
        let listed = identities
        let lease = ExportLease()
        exports.append(lease)
        defer { exports.removeAll { $0 === lease } }
        if let failure = await Self.failureOffMain({ () throws(Failure) in try write(listed, lease) }) {
            guard let notice = describe(failure) else { return false }
            if notice == .filesChanged { reload(root: rootURL) }
            lastError = notice
            return false
        }
        lastError = nil
        return true
    }

    @concurrent
    private static func failureOffMain<Failure: Error>(
        _ work: @Sendable () throws(Failure) -> Void
    ) async -> Failure? {
        do throws(Failure) {
            try work()
            return nil
        } catch {
            return error
        }
    }
}
