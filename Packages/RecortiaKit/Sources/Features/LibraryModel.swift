import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Observation

/// What a library action could not do, for a localized message in the window.
public enum LibraryFailure: Error, Hashable, Sendable {
    case unreadable
    case trashFailed
    case restoreFailed
    case moveFailed
    case invalidFolderName
    case copyFailed
    /// Another export or import holds the shared slot; trying again later works.
    case busy
}

/// A batch's completed steps and, when it stopped early, why.
struct LibraryBatch<Record: Sendable>: Sendable {
    var records: [Record] = []
    var failure: LibraryStoreError?
}

/// Runs every file-system step of the library one at a time, off the main actor (ADR-015 §4).
/// Serializing them keeps the source-app index's read-modify-write from racing a save.
actor LibraryWorker {
    let store: LibraryStore

    init(store: LibraryStore) { self.store = store }

    func scan(_ root: URL) throws(LibraryStoreError) -> [LibraryItem] { try store.scan(root: root) }

    /// Refuses to start once the asking task is cancelled (a lock or sleep), even if it waited
    /// here behind a long scan (SEC-07).
    func save(_ snapshot: ShareSnapshot, root: URL, appName: String?, organizeByApp: Bool)
        throws(LibraryStoreError) -> LibraryItem
    {
        guard !Task.isCancelled else { throw .cancelled }
        return try store.save(snapshot, in: root, appName: appName, organizeByApp: organizeByApp)
    }

    func trash(_ items: [LibraryItem], root: URL) -> LibraryBatch<LibraryTrashUndoRecord> {
        var batch = LibraryBatch<LibraryTrashUndoRecord>()
        do throws(LibraryStoreError) { try store.trash(items, in: root, recording: &batch.records) } catch {
            batch.failure = error
        }
        return batch
    }

    func restore(_ records: [LibraryTrashUndoRecord], root: URL) throws(LibraryStoreError) -> Int {
        try store.restore(records, in: root)
    }

    func move(_ items: [LibraryItem], to folder: String?, root: URL) -> LibraryBatch<LibraryMoveRecord> {
        var batch = LibraryBatch<LibraryMoveRecord>()
        do throws(LibraryStoreError) {
            try store.move(items, toFolder: folder, in: root, recording: &batch.records)
        } catch { batch.failure = error }
        return batch
    }

    func createFolder(_ name: String, root: URL) throws(LibraryStoreError) -> String {
        try store.createFolder(named: name, in: root)
    }

    func undoMoves(_ records: [LibraryMoveRecord], root: URL) throws(LibraryStoreError) -> Int {
        try store.undoMoves(records, in: root)
    }

    func organizePlan(root: URL) throws(LibraryStoreError) -> [LibraryOrganizeMove] {
        store.readIndex(in: root).organizePlan(for: try store.scan(root: root))
    }

    func organize(_ plan: [LibraryOrganizeMove], root: URL) -> LibraryBatch<LibraryMoveRecord> {
        var batch = LibraryBatch<LibraryMoveRecord>()
        do throws(LibraryStoreError) { try store.organize(plan, in: root, recording: &batch.records) } catch {
            batch.failure = error
        }
        return batch
    }

    func fileURL(_ item: LibraryItem, root: URL) throws(LibraryStoreError) -> URL {
        try store.validatedFileURL(for: item, in: root)
    }

    func thumbnail(_ item: LibraryItem, root: URL) -> CGImage? { store.loadThumbnail(for: item, in: root) }
}

/// The opt-in sanitized local capture library's window state (ADR-015). Every disk step runs on
/// `LibraryWorker`; a result is applied only while the root it was started for is still current.
@MainActor
@Observable
public final class LibraryModel {
    public private(set) var rootURL: URL?
    public private(set) var items: [LibraryItem] = []
    public var selectedFolder: String? = nil
    public var searchQuery: String = ""
    public var viewMode: LibraryViewMode = .grid
    /// Selected captures by relative path, which survives a rescan (item ids do not).
    public var selection: Set<String> = []
    public private(set) var undoStack: [LibraryUndoBatch] = []
    public private(set) var lastFailure: LibraryFailure?
    /// The Organize Now preview waiting for the person's confirmation.
    public private(set) var organizePlan: [LibraryOrganizeMove]?

    @ObservationIgnored private let worker: LibraryWorker
    @ObservationIgnored private var generation = 0
    private static let maxUndoBatches = 20

    public init(store: LibraryStore = LibraryStore()) {
        worker = LibraryWorker(store: store)
    }

    public var folders: [LibraryFolderSummary] {
        var grouped: [String: (count: Int, latest: Date)] = [:]
        for item in items {
            guard let key = item.folderName, !key.isEmpty else { continue }
            let existing = grouped[key]
            grouped[key] = ((existing?.count ?? 0) + 1, max(existing?.latest ?? .distantPast, item.createdAt))
        }
        return grouped.map { LibraryFolderSummary(name: $0.key, count: $0.value.count, latestDate: $0.value.latest) }
            .sorted { $0.latestDate > $1.latestDate }
    }

    public var filteredItems: [LibraryItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            if let folder = selectedFolder {
                guard folder.isEmpty ? item.folderName == nil : item.folderName == folder else { return false }
            }
            guard !query.isEmpty else { return true }
            return item.filename.localizedCaseInsensitiveContains(query)
                || item.folderName?.localizedCaseInsensitiveContains(query) == true
        }
    }

    public var selectedItems: [LibraryItem] { filteredItems.filter { selection.contains($0.relativePath) } }
    public var canUndo: Bool { !undoStack.isEmpty }

    public func selectAll() { selection = Set(filteredItems.map(\.relativePath)) }

    /// Starts a rescan of `root` and returns at once; `refresh` awaits it.
    public func reload(root: URL?) {
        Task { await refresh(root: root) }
    }

    /// Rescans `root` (or forgets the library when nil). A scan that finishes after another
    /// started, or after the root changed, is dropped.
    public func refresh(root: URL?) async {
        if root != rootURL {
            undoStack = []
            organizePlan = nil
        }
        rootURL = root
        generation += 1
        let mine = generation
        guard let root else {
            items = []
            selection = []
            lastFailure = nil
            return
        }
        let result: Result<[LibraryItem], LibraryStoreError>
        do throws(LibraryStoreError) {
            result = .success(try await worker.scan(root))
        } catch {
            result = .failure(error)
        }
        guard mine == generation, rootURL == root else { return }
        switch result {
        case .success(let scanned):
            items = scanned
            selection = selection.intersection(scanned.map(\.relativePath))
            lastFailure = nil
        case .failure:
            items = []
            lastFailure = .unreadable
        }
    }

    /// Saves one sanitized snapshot into `root` and rescans when it is still the open library.
    @discardableResult
    public func archive(_ snapshot: ShareSnapshot, root: URL, appName: String?, organizeByApp: Bool) async -> Bool {
        do throws(LibraryStoreError) {
            _ = try await worker.save(snapshot, root: root, appName: appName, organizeByApp: organizeByApp)
        } catch {
            return false
        }
        if rootURL == root { await refresh(root: root) }
        return true
    }

    /// Keeps a new capture in the library (ADR-015 §2 and its amendment). With an editor it waits
    /// for automatic masking and keeps the frozen masked session; a capture that needs masking but
    /// has no editor, masking that fails, a closed editor, cancellation (lock or sleep), a render
    /// failure, or `isStillEnabled` turning false keeps nothing. Every pixel comes from `render`,
    /// which makes a sanitized `ShareSnapshot`.
    @discardableResult
    public func archiveCapture(
        _ session: DocumentSession, editor: EditorModel?, masks: Bool, root: URL, appName: String?,
        organizeByApp: Bool,
        render: (DocumentSession) async throws -> ShareSnapshot,
        isStillEnabled: () -> Bool
    ) async -> Bool {
        if masks, editor == nil { return false }
        var kept: DocumentSession? = session
        if let editor { kept = await editor.libraryArchiveBaseline() }
        guard let kept, !Task.isCancelled, let snapshot = try? await render(kept), !Task.isCancelled,
            isStillEnabled()
        else { return false }
        return await archive(snapshot, root: root, appName: appName, organizeByApp: organizeByApp)
    }

    public func loadThumbnail(for item: LibraryItem, in root: URL) async -> CGImage? {
        await worker.thumbnail(item, root: root)
    }

    public func trash(_ targets: [LibraryItem]) async {
        guard let root = rootURL, !targets.isEmpty else { return }
        let batch = await worker.trash(targets, root: root)
        // The person chose another library meanwhile: this result belongs to the old one.
        guard rootURL == root else { return }
        if !batch.records.isEmpty { pushUndo(.trash(batch.records)) }
        if batch.failure != nil { lastFailure = .trashFailed }
        await refresh(root: root)
    }

    public func trashOlderThan(_ age: LibraryCleanupAge, now: Date = Date()) async {
        await trash(LibraryStore.itemsOlderThan(age, from: items, now: now))
    }

    /// Moves `targets` into `folder` (nil: Unfiled), one Undo step.
    public func move(_ targets: [LibraryItem], toFolder folder: String?) async {
        guard let root = rootURL, !targets.isEmpty else { return }
        let batch = await worker.move(targets, to: folder, root: root)
        guard rootURL == root else { return }
        if !batch.records.isEmpty { pushUndo(.move(batch.records)) }
        if let failure = batch.failure {
            lastFailure = failure == .invalidFolderName ? .invalidFolderName : .moveFailed
        }
        await refresh(root: root)
    }

    /// Creates a folder named `name` and moves `targets` into it, one Undo step.
    public func moveToNewFolder(_ targets: [LibraryItem], named name: String) async {
        guard let root = rootURL else { return }
        let folder: String
        do throws(LibraryStoreError) {
            folder = try await worker.createFolder(name, root: root)
        } catch {
            if rootURL == root { lastFailure = .invalidFolderName }
            return
        }
        guard rootURL == root else { return }
        await move(targets, toFolder: folder)
    }

    /// Builds the Organize Now preview from the source-app index; nothing moves yet.
    public func prepareOrganize() async {
        guard let root = rootURL else { return }
        do throws(LibraryStoreError) {
            let plan = try await worker.organizePlan(root: root)
            guard rootURL == root else { return }
            organizePlan = plan
        } catch {
            if rootURL == root { lastFailure = .unreadable }
        }
    }

    public func cancelOrganize() { organizePlan = nil }

    /// Applies the previewed plan as one Undo step.
    public func confirmOrganize() async {
        guard let root = rootURL, let plan = organizePlan else { return }
        organizePlan = nil
        guard !plan.isEmpty else { return }
        let batch = await worker.organize(plan, root: root)
        guard rootURL == root else { return }
        if !batch.records.isEmpty { pushUndo(.move(batch.records)) }
        if batch.failure != nil { lastFailure = .moveFailed }
        await refresh(root: root)
    }

    /// Undoes the newest Trash, Move or Organize step.
    public func undo() async {
        guard let root = rootURL, let batch = undoStack.popLast() else { return }
        var failed = false
        do throws(LibraryStoreError) {
            switch batch {
            case .trash(let records): _ = try await worker.restore(records, root: root)
            case .move(let records): _ = try await worker.undoMoves(records, root: root)
            }
        } catch {
            failed = true
        }
        guard rootURL == root else { return }
        if failed {
            if case .trash = batch { lastFailure = .restoreFailed } else { lastFailure = .moveFailed }
        }
        await refresh(root: root)
    }

    public func clearFailure() { lastFailure = nil }

    /// The validated file for `item`, or nil when it left the library or became unsafe.
    public func fileURL(for item: LibraryItem) async -> URL? {
        guard let root = rootURL else { return nil }
        return try? await worker.fileURL(item, root: root)
    }

    /// Copies `item` the way every export leaves the app: the file is admitted and decoded like
    /// File › Open, then copied through `ExportCoordinator` as a fresh sanitized `ShareSnapshot`.
    /// Its bytes never go to the pasteboard directly. The decoded asset is released afterwards.
    @discardableResult
    public func copy(
        _ item: LibraryItem, importer: ImageImporter, assets: any ImageAssetService, export: ExportCoordinator
    ) async -> ExportOutcome {
        guard let url = await fileURL(for: item) else {
            lastFailure = .copyFailed
            return .failed(.accessDenied)
        }
        let info: ImageAssetInfo
        do throws(ImportFailure) {
            let admission = try importer.admit { .file(url) }
            info = try await importer.importImage(admission)
        } catch {
            lastFailure = error == .busy ? .busy : .copyFailed
            return .failed(.renderFailed)
        }
        defer { assets.release(info.id) }
        let session = DocumentSession(document: Document(asset: info))
        let outcome = await export.export(.copy, session: session, currentSession: { session })
        switch outcome {
        case .rejectedBusy: lastFailure = .busy
        case .failed: lastFailure = .copyFailed
        default: break
        }
        return outcome
    }

    private func pushUndo(_ batch: LibraryUndoBatch) {
        undoStack.append(batch)
        if undoStack.count > Self.maxUndoBatches { undoStack.removeFirst() }
    }
}
