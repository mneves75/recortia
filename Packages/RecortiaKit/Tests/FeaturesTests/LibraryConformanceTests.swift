import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Testing

@testable import Features

@Suite("LibraryModel follows LibraryThumbnail.tla and LibraryArchive.tla (ADR-015)")
@MainActor
struct LibraryConformanceTests {
    @Test("Thumbnail requests, retires, late completions, and cache eviction conform to LibraryThumbnail.tla")
    func thumbnails() async throws {
        // Scenario 1: concurrent requests, retire before completion, late completion dropped, eviction at limit 2.
        do {
            let run = try ThumbnailRun()
            var lines = [TraceLine(action: nil, params: [], state: run.state)]
            let steps: [ThumbnailRun.Move] = [
                .request("a"),
                .request("b"),
                .retire("a"),
                .complete("a", true),
                .complete("b", true),
                .request("c"),
                .complete("c", true),
                .retire("b"),
                .retire("c"),
            ]
            for move in steps { lines += try await run.trace(move) }
            try await SpecTrace.check(lines, against: "LibraryThumbnail")
        }

        // Scenario 2: failed decode clears pending without caching; retry succeeds; limit=2 evicts oldest.
        do {
            let run = try ThumbnailRun()
            var lines = [TraceLine(action: nil, params: [], state: run.state)]
            let steps: [ThumbnailRun.Move] = [
                .request("a"),
                .complete("a", false),
                .request("a"),
                .complete("a", true),
                .request("b"),
                .complete("b", true),
                .request("c"),
                .complete("c", true),
            ]
            #expect(run.cachedCount == 0)
            for move in steps { lines += try await run.trace(move) }
            #expect(run.cachedCount == 2)
            try await SpecTrace.check(lines, against: "LibraryThumbnail")
        }
    }

    @Test("Library copies, withdrawals, stale scans, adoptions, and reloads conform to LibraryArchive.tla")
    func archive() async throws {
        // Scenario 1: w1 saves + scans; w2 starts, closes mid-copy, gets withdrawn and refused; w1 finishes.
        do {
            let run = ArchiveRun()
            var lines = [TraceLine(action: nil, params: [], state: run.state)]
            let steps: [ArchiveRun.Move] = [
                .capture("w1", "a"),
                .capture("w2", "b"),
                .save("w1"),
                .startScan("w1"),
                .readFolder("w1"),
                .close("w2"),
                .withdraw("w2"),
                .refuse("w2"),
                .finishScan("w1"),
                .startScan("w2"),
                .readFolder("w2"),
                .finishScan("w2"),
            ]
            for move in steps { lines += try await run.trace(move) }
            try await SpecTrace.check(lines, against: "LibraryArchive")
        }

        // Scenario 2: stale scan after Reload retries instead of bringing back a trashed row; Fail + Adopt.
        do {
            let run = ArchiveRun()
            var lines = [TraceLine(action: nil, params: [], state: run.state)]
            let steps: [ArchiveRun.Move] = [
                .capture("w1", "a"),
                .save("w1"),
                .startScan("w1"),
                .readFolder("w1"),
                .finishScan("w1"),
                .capture("w2", "b"),
                .save("w2"),
                .startScan("w2"),
                .readFolder("w2"),
                .reload("a"),
                .finishScan("w2"),
                .startScan("w2"),
                .readFolder("w2"),
                .adopt("w2"),
                .startScan("w2"),
                .readFolder("w2"),
                .finishScan("w2"),
                .capture("w1", "c"),
                .fail("w1"),
                .startScan("w1"),
                .readFolder("w1"),
                .finishScan("w1"),
            ]
            for move in steps { lines += try await run.trace(move) }
            try await SpecTrace.check(lines, against: "LibraryArchive")
        }
    }
}

@MainActor
private final class WeakBox<T: AnyObject> {
    weak var value: T?
}

@MainActor
private final class ThumbnailRun {
    enum Move: Hashable {
        case request(String)
        case retire(String)
        case complete(String, Bool)
    }

    private let root = URL(fileURLWithPath: "/tmp/recortia-thumb-conformance")
    private let rootID = LibraryStore.RootIdentity(device: 1, inode: 100, birthSeconds: 1, birthNanoseconds: 0)
    private let sampleImage: CGImage
    private let box = WeakBox<ThumbnailRun>()
    private let model: LibraryModel
    private var allItems: [String: LibraryItem] = [:]
    private var live: Set<String> = ["a", "b", "c"]
    private var pending: [String: Pending<CGImage?>] = [:]
    private var ready: Set<String> = []
    private var tasks: [String: Task<CGImage?, Never>] = [:]

    var cachedCount: Int { model.cachedThumbnailCount }

    init() throws {
        sampleImage = try #require(makeImage(width: 4, height: 4))
        for name in ["a", "b", "c"] {
            allItems[name] = LibraryItem(
                relativePath: "\(name).png", filename: "\(name).png", folderName: nil,
                createdAt: Date(timeIntervalSince1970: 100), byteCount: 16)
        }
        let box = self.box
        let rootID = self.rootID
        let ops = LibraryModel.LibraryOperations(
            rootIdentity: { _ in rootID },
            save: { _, _, _, _, _ in .failure(.canceled) },
            scanSync: { _, next in
                guard let run = box.value else { return nil }
                return (rootID, run.live.sorted().compactMap { run.allItems[$0] }, next)
            },
            scanAsync: { _, next in (rootID, [], next) },
            loadThumbnail: { item, _ in
                let name = item.filename.replacingOccurrences(of: ".png", with: "")
                let waiter = await MainActor.run { () -> Pending<CGImage?>? in
                    guard let run = box.value else { return nil }
                    let w = run.pending[name] ?? Pending<CGImage?>()
                    run.pending[name] = w
                    return w
                }
                guard let waiter else { return nil }
                return await waiter.wait()
            })
        model = LibraryModel(operations: ops, thumbnailLimit: 2)
        box.value = self
        model.reload(root: root)
    }

    var state: [String: Any] {
        ["live": live.sorted(), "pending": pending.keys.sorted(), "ready": ready.sorted()]
    }

    func trace(_ move: Move) async throws -> [TraceLine] {
        let step: SpecStep
        switch move {
        case .request(let id):
            guard let item = allItems[id] else { return [] }
            let waiter = Pending<CGImage?>()
            pending[id] = waiter
            tasks[id] = Task { [model, root] in await model.loadThumbnail(for: item, in: root) }
            await drain(16)
            step = SpecStep("Request", id)
        case .retire(let id):
            live.remove(id)
            ready.remove(id)
            model.reload(root: root)
            step = SpecStep("Retire", id)
        case .complete(let id, let ok):
            guard let waiter = pending.removeValue(forKey: id) else { return [] }
            waiter.resolve(ok ? sampleImage : nil)
            _ = await tasks.removeValue(forKey: id)?.value
            if ok && live.contains(id) {
                ready = live.filter { model.hasCachedThumbnail(for: allItems[$0]!.id) }
                #expect(ready.count <= 2)
                #expect(ready.count == model.cachedThumbnailCount)
            }
            step = SpecStep("Complete", id, ok)
        }
        return [TraceLine(action: step.action, params: step.params, state: state)]
    }
}

@MainActor
private final class ArchiveRun {
    enum Move: Hashable {
        case capture(String, String)
        case close(String)
        case withdraw(String)
        case save(String)
        case refuse(String)
        case fail(String)
        case startScan(String)
        case readFolder(String)
        case finishScan(String)
        case adopt(String)
        case reload(String)
    }

    private struct WriterState: Hashable {
        var phase = "idle"
        var lease = "none"
        var file = "none"
        var pixels = "none"
        var started = 0
        var seen: Set<String> = []
    }

    private let h = EditorHarness()
    private let rootA = URL(fileURLWithPath: "/tmp/recortia-archive-a")
    private let rootID1 = LibraryStore.RootIdentity(device: 1, inode: 1, birthSeconds: 1, birthNanoseconds: 0)
    private let rootID2 = LibraryStore.RootIdentity(device: 1, inode: 2, birthSeconds: 1, birthNanoseconds: 0)
    private var currentRootID: LibraryStore.RootIdentity
    private let box = WeakBox<ArchiveRun>()
    private let model: LibraryModel
    private var disk: Set<String> = []
    private var listed: Set<String> = []
    private var revision = 0
    private var reloads = 0
    private var unused: Set<String> = ["a", "b", "c"]
    private var withdrawn: Set<String> = []
    private var writers: [String: WriterState] = ["w1": WriterState(), "w2": WriterState()]
    private var leases: [String: ExportLease] = [:]
    private var docIDs: [String: DocumentID] = [:]
    private var saveWaiters: [String: Pending<Result<LibraryItem, LibraryStoreError>>] = [:]
    private var scanWaiters: [String: Pending<LibraryModel.Scan?>] = [:]
    private var nextScanWriters: [String] = []
    private var archiveTasks: [String: Task<LibraryStoreError?, Never>] = [:]

    init() {
        currentRootID = rootID1
        let box = self.box
        let ops = LibraryModel.LibraryOperations(
            rootIdentity: { _ in box.value?.currentRootID },
            save: { _, _, _, _, lease in
                let waiter = await MainActor.run { () -> Pending<Result<LibraryItem, LibraryStoreError>>? in
                    guard let run = box.value,
                        let key = run.leases.first(where: { $0.value === lease })?.key
                    else { return nil }
                    let w = Pending<Result<LibraryItem, LibraryStoreError>>()
                    run.saveWaiters[key] = w
                    return w
                }
                guard let waiter else { return .failure(.canceled) }
                return await waiter.wait()
            },
            scanSync: { _, next in
                guard let run = box.value else { return nil }
                let items = run.disk.sorted().map { name in
                    LibraryItem(
                        relativePath: "\(name).png", filename: "\(name).png", folderName: nil,
                        createdAt: Date(timeIntervalSince1970: 10), byteCount: 1)
                }
                return (run.currentRootID, items, next)
            },
            scanAsync: { _, next in
                let waiter = await MainActor.run { () -> Pending<LibraryModel.Scan?>? in
                    guard let run = box.value, !run.nextScanWriters.isEmpty else { return nil }
                    let key = run.nextScanWriters.removeFirst()
                    let w = Pending<LibraryModel.Scan?>()
                    run.scanWaiters[key] = w
                    return w
                }
                guard let waiter, let scan = await waiter.wait() else { return nil }
                return (scan.root, scan.items, next)
            },
            loadThumbnail: { _, _ in nil })
        model = LibraryModel(operations: ops)
        box.value = self
        model.reload(root: rootA)
    }

    var state: [String: Any] {
        ["disk": disk.sorted(), "listed": listed.sorted()]
    }

    func trace(_ move: Move) async throws -> [TraceLine] {
        let step: SpecStep
        switch move {
        case .capture(let w, let f):
            let docID = DocumentID()
            docIDs[w] = docID
            let lease = h.export.beginLibraryCopy(of: docID)
            leases[w] = lease
            unused.remove(f)
            withdrawn.remove(w)
            writers[w] = WriterState(phase: "rendering", lease: "active", file: f, pixels: "kept")
            let snap = ShareSnapshot(
                documentID: docID, revision: 1, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 1, height: 1), bytes: Data([1]),
                filename: ExportName(literal: "\(f).png"))
            archiveTasks[w] = Task { [model, rootA] in
                do throws(LibraryStoreError) {
                    try await model.archive(snap, in: rootA, appName: nil, organizeByApp: false, lease: lease)
                    return nil
                } catch {
                    return error
                }
            }
            await drain(16)
            step = SpecStep("Capture", w, f)
        case .close(let w):
            var ws = writers[w]!
            if let docID = docIDs[w] {
                h.export.afterLibraryCopy(of: docID) { [weak self] in
                    self?.writers[w]?.pixels = "none"
                }
            }
            ws.pixels = ws.phase == "rendering" ? "leaving" : "none"
            writers[w] = ws
            step = SpecStep("Close", w)
        case .withdraw(let w):
            withdrawn.insert(w)
            if let docID = docIDs[w] { h.export.revokeLibraryCopy(of: docID) }
            writers[w]?.lease = "revoked"
            step = SpecStep("Withdraw", w)
        case .save(let w):
            let ws = writers[w]!, lease = leases[w]!, waiter = saveWaiters.removeValue(forKey: w)!
            let item = LibraryItem(
                relativePath: "\(ws.file).png", filename: "\(ws.file).png", folderName: nil,
                createdAt: Date(timeIntervalSince1970: 10), byteCount: 1)
            try #require(lease.whileValid { item } != nil)
            disk.insert(ws.file)
            nextScanWriters.append(w)
            waiter.resolve(.success(item))
            await drain(16)
            writers[w]?.phase = "saved"
            writers[w]?.lease = "claimed"
            if writers[w]?.pixels == "leaving" { writers[w]?.pixels = "none" }
            h.export.endLibraryCopy(lease)
            step = SpecStep("Save", w)
        case .refuse(let w):
            let lease = leases[w]!, waiter = saveWaiters.removeValue(forKey: w)!
            try #require(lease.isRevoked)
            nextScanWriters.append(w)
            waiter.resolve(.failure(.canceled))
            await drain(16)
            writers[w]?.phase = "saved"
            if writers[w]?.pixels == "leaving" { writers[w]?.pixels = "none" }
            h.export.endLibraryCopy(lease)
            step = SpecStep("Refuse", w)
        case .fail(let w):
            let lease = leases[w]!, waiter = saveWaiters.removeValue(forKey: w)!
            try #require(ExportCoordinator.libraryCopyFailure(LibraryStoreError.writeFailed(.diskFull)) == .diskFull)
            nextScanWriters.append(w)
            waiter.resolve(.failure(.writeFailed(.diskFull)))
            await drain(16)
            writers[w]?.phase = "saved"
            writers[w]?.lease = "reported"
            if writers[w]?.pixels == "leaving" { writers[w]?.pixels = "none" }
            h.export.endLibraryCopy(lease)
            step = SpecStep("Fail", w)
        case .startScan(let w):
            writers[w]?.phase = "started"
            writers[w]?.started = revision
            writers[w]?.seen = []
            step = SpecStep("StartScan", w)
        case .readFolder(let w):
            writers[w]?.phase = "read"
            writers[w]?.seen = disk
            step = SpecStep("ReadFolder", w)
        case .finishScan(let w):
            let ws = writers[w]!, waiter = scanWaiters.removeValue(forKey: w)!
            let items = ws.seen.sorted().map { name in
                LibraryItem(
                    relativePath: "\(name).png", filename: "\(name).png", folderName: nil,
                    createdAt: Date(timeIntervalSince1970: 10), byteCount: 1)
            }
            if ws.started == revision {
                listed = ws.seen
                revision += 1
                waiter.resolve((currentRootID, items, LibraryStore.ScanIdentities()))
                _ = await archiveTasks.removeValue(forKey: w)?.value
                writers[w]?.phase = "idle"
                writers[w]?.started = 0
                writers[w]?.seen = []
            } else {
                nextScanWriters.append(w)
                waiter.resolve((currentRootID, items, LibraryStore.ScanIdentities()))
                await drain(16)
                writers[w]?.phase = "saved"
            }
            step = SpecStep("FinishScan", w)
        case .adopt(let w):
            let waiter = scanWaiters.removeValue(forKey: w)!
            reloads += 1
            let otherID = currentRootID == rootID1 ? rootID2 : rootID1
            listed = []
            revision += 1
            nextScanWriters.append(w)
            waiter.resolve((otherID, [], LibraryStore.ScanIdentities()))
            currentRootID = otherID
            await drain(16)
            writers[w]?.phase = "saved"
            step = SpecStep("Adopt", w)
        case .reload(let removed):
            reloads += 1
            if !removed.isEmpty { disk.remove(removed) }
            listed = disk
            revision += 1
            model.reload(root: rootA)
            // Reload lives inside Next in LibraryArchive.tla because its parameter ranges over `listed`.
            step = SpecStep("Next")
        }
        return [TraceLine(action: step.action, params: step.params, state: state)]
    }
}
