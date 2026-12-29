import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Testing

@testable import Features

@Suite("LibraryModel follows LibraryThumbnail.tla and LibraryArchive.tla (ADR-015)")
@MainActor
struct LibraryConformanceTests {
    @Test("Thumbnail requests, retires, late completions, cache eviction, and resets explore LibraryThumbnail.tla")
    func thumbnails() async throws {
        try await SpecTrace.explore(
            try ThumbnailRun(), against: "LibraryThumbnail",
            actions: ["Request", "Retire", "Complete", "Again"])
    }

    @Test("Library copies, withdrawals, stale scans, adoptions, and reloads explore LibraryArchive.tla")
    func archive() async throws {
        try await SpecTrace.explore(
            ArchiveRun(mode: .singleWriterFull), against: "LibraryArchive",
            actions: [
                "Capture", "Close", "Withdraw", "Save", "Refuse", "Fail",
                "StartScan", "ReadFolder", "FinishScan", "Adopt", "Next", "Again",
            ])
    }

    @Test("Two concurrent Library writers interleave captures, withdrawals, saves, and stale scans")
    func archiveConcurrentWriters() async throws {
        try await SpecTrace.explore(
            ArchiveRun(mode: .twoWriterConcurrency), against: "LibraryArchive",
            actions: [
                "Capture", "Withdraw", "Save", "Refuse",
                "StartScan", "ReadFolder", "FinishScan", "Again",
            ])
    }
}

@MainActor
private final class WeakBox<T: AnyObject> {
    weak var value: T?
}

@MainActor
private final class ThumbnailRun: SpecSystem {
    enum Move: Hashable {
        case request(String)
        case retire(String)
        case complete(String, Bool)
        case again
    }

    private static let allNames = ["a", "b", "c"]
    private let root = URL(fileURLWithPath: "/tmp/recortia-thumb-conformance")
    private let rootID = LibraryStore.RootIdentity(device: 1, inode: 100, birthSeconds: 1, birthNanoseconds: 0)
    private let sampleImage: CGImage
    private let box = WeakBox<ThumbnailRun>()
    private let model: LibraryModel
    private var allItems: [String: LibraryItem] = [:]
    private var diskLive: Set<String> = Set(allNames)
    private var pending: [String: Pending<CGImage?>] = [:]
    private var tasks: [String: Task<CGImage?, Never>] = [:]

    init() throws {
        sampleImage = try #require(makeImage(width: 4, height: 4))
        for name in Self.allNames {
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
                return (rootID, run.diskLive.sorted().compactMap { run.allItems[$0] }, next)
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

    private var observedLive: Set<String> {
        Set(model.items.map { $0.filename.replacingOccurrences(of: ".png", with: "") })
    }

    private var observedReady: Set<String> {
        Set(Self.allNames.filter { model.hasCachedThumbnail(for: allItems[$0]!.id) })
    }

    var state: [String: AnyHashable] {
        [
            "live": observedLive.sorted(),
            "pending": pending.keys.sorted(),
            "ready": observedReady.sorted(),
        ]
    }

    var place: AnyHashable {
        [observedLive.sorted(), pending.keys.sorted(), observedReady.sorted()] as [AnyHashable]
    }

    var moves: [Move] {
        let live = observedLive
        let ready = observedReady
        if live.isEmpty && pending.isEmpty { return [.again] }
        var out: [Move] = []
        for id in Self.allNames {
            if live.contains(id) && !ready.contains(id) && pending[id] == nil {
                out.append(.request(id))
            }
            if live.contains(id) {
                out.append(.retire(id))
            }
            if pending[id] != nil {
                out.append(.complete(id, true))
                out.append(.complete(id, false))
            }
        }
        return out
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        switch move {
        case .request(let id):
            guard let item = allItems[id] else { return [] }
            let waiter = Pending<CGImage?>()
            pending[id] = waiter
            tasks[id] = Task { [model, root] in await model.loadThumbnail(for: item, in: root) }
            await drain(16)
            return [SpecStep("Request", id)]
        case .retire(let id):
            diskLive.remove(id)
            model.reload(root: root)
            try #require(!observedLive.contains(id) && !observedReady.contains(id))
            return [SpecStep("Retire", id)]
        case .complete(let id, let ok):
            guard let waiter = pending.removeValue(forKey: id) else { return [] }
            let wasLive = observedLive.contains(id)
            waiter.resolve(ok ? sampleImage : nil)
            let returned = await tasks.removeValue(forKey: id)?.value
            try #require((returned != nil) == (ok && wasLive))
            try #require(observedReady.count <= 2)
            return [SpecStep("Complete", id, ok)]
        case .again:
            diskLive = Set(Self.allNames)
            model.reload(root: root)
            try #require(observedLive == Set(Self.allNames) && observedReady.isEmpty)
            return [SpecStep("Again")]
        }
    }
}

@MainActor
private final class ArchiveRun: SpecSystem {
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
        case reload(String?)
        case again
    }

    private struct WriterState: Hashable {
        var phase = "idle"
        var lease = "none"
        var file = "none"
        var pixels = "none"
        var started = 0
        var seen: Set<String> = []

        var json: [String: AnyHashable] {
            [
                "phase": phase,
                "lease": lease,
                "file": file,
                "pixels": pixels,
                "started": started,
                "seen": seen.sorted(),
            ]
        }
    }

    enum Mode { case singleWriterFull, twoWriterConcurrency }

    private static let allFiles = ["a", "b", "c"]
    private static let writerNames = ["w1", "w2"]
    private static let maxReloads = 1

    private let mode: Mode
    private let h = EditorHarness()
    private let rootA = URL(fileURLWithPath: "/tmp/recortia-archive-a")
    private let rootID1 = LibraryStore.RootIdentity(device: 1, inode: 1, birthSeconds: 1, birthNanoseconds: 0)
    private let rootID2 = LibraryStore.RootIdentity(device: 1, inode: 2, birthSeconds: 1, birthNanoseconds: 0)
    private var currentRootID: LibraryStore.RootIdentity
    private let box = WeakBox<ArchiveRun>()
    private let model: LibraryModel
    private var baselineRevision = 0
    private var disk: Set<String> = []
    private var reloads = 0
    private var unused: Set<String> = Set(allFiles)
    private var withdrawn: Set<String> = []
    private var writers: [String: WriterState] = ["w1": WriterState(), "w2": WriterState()]
    private var leases: [String: ExportLease] = [:]
    private var docIDs: [String: DocumentID] = [:]
    private var saveWaiters: [String: Pending<Result<LibraryItem, LibraryStoreError>>] = [:]
    private var scanWaiters: [String: Pending<LibraryModel.Scan?>] = [:]
    private var nextScanWriters: [String] = []
    private var archiveTasks: [String: Task<LibraryStoreError?, Never>] = [:]

    init(mode: Mode) {
        self.mode = mode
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
        baselineRevision = model.currentRevision
    }

    private var observedListed: Set<String> {
        Set(model.items.map { $0.filename.replacingOccurrences(of: ".png", with: "") })
    }

    private var observedRevision: Int { model.currentRevision - baselineRevision }

    var state: [String: AnyHashable] {
        var writerJSON: [String: AnyHashable] = [:]
        for name in Self.writerNames { writerJSON[name] = writers[name]!.json }
        return [
            "disk": disk.sorted(),
            "listed": observedListed.sorted(),
            "revision": observedRevision,
            "reloads": reloads,
            "withdrawn": withdrawn.sorted(),
            "unused": unused.sorted(),
            "writers": writerJSON,
        ]
    }

    var place: AnyHashable { state }

    var moves: [Move] {
        var out: [Move] = []
        let allIdle = Self.writerNames.allSatisfy { writers[$0]!.phase == "idle" }
        if allIdle && (unused.count < Self.allFiles.count || !disk.isEmpty || reloads > 0) {
            out.append(.again)
        }
        switch mode {
        case .singleWriterFull:
            if unused.count == 3, writers["w1"]!.phase == "idle" {
                out.append(.capture("w1", "a"))
            }
            let ws = writers["w1"]!
            if ws.pixels == "kept" { out.append(.close("w1")) }
            switch ws.phase {
            case "rendering":
                if !withdrawn.contains("w1") { out.append(.withdraw("w1")) }
                if leases["w1"]?.isRevoked == false {
                    out.append(.save("w1"))
                    out.append(.fail("w1"))
                } else if leases["w1"]?.isRevoked == true {
                    out.append(.refuse("w1"))
                }
            case "started":
                if !withdrawn.contains("w1") && ws.lease == "failed" { out.append(.withdraw("w1")) }
                out.append(.readFolder("w1"))
            case "read":
                if !withdrawn.contains("w1") && ws.lease == "failed" { out.append(.withdraw("w1")) }
                out.append(.finishScan("w1"))
                if ws.started == observedRevision && reloads < Self.maxReloads {
                    out.append(.adopt("w1"))
                }
            default:
                break
            }
            if reloads < Self.maxReloads {
                out.append(.reload(observedListed.sorted().first))
            }
        case .twoWriterConcurrency:
            let w1Phase = writers["w1"]!.phase
            if unused.count == 3, w1Phase == "idle" {
                out.append(.capture("w1", "a"))
            } else if unused.count == 2, writers["w2"]!.phase == "idle",
                w1Phase == "rendering" || w1Phase == "read"
            {
                out.append(.capture("w2", "b"))
            }
            for w in Self.writerNames {
                let ws = writers[w]!
                switch ws.phase {
                case "rendering":
                    if !withdrawn.contains(w) { out.append(.withdraw(w)) }
                    if leases[w]?.isRevoked == false {
                        out.append(.save(w))
                    } else if leases[w]?.isRevoked == true {
                        out.append(.refuse(w))
                    }
                case "started":
                    out.append(.readFolder(w))
                case "read":
                    out.append(.finishScan(w))
                default:
                    break
                }
            }
        }
        return out
    }

    func make(_ move: Move) async throws -> [SpecStep] {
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
            try #require(saveWaiters[w] != nil && !lease.isRevoked)
            return [SpecStep("Capture", w, f)]

        case .close(let w):
            if let docID = docIDs[w] {
                h.export.afterLibraryCopy(of: docID) { [weak self] in
                    self?.writers[w]?.pixels = "none"
                }
            }
            let isRendering = writers[w]?.phase == "rendering"
            writers[w]?.pixels = isRendering ? "leaving" : "none"
            return [SpecStep("Close", w)]

        case .withdraw(let w):
            withdrawn.insert(w)
            if writers[w]?.lease == "active" {
                if let docID = docIDs[w] { h.export.revokeLibraryCopy(of: docID) }
                let lease = try #require(leases[w])
                try #require(lease.isRevoked)
                writers[w]?.lease = "revoked"
            }
            return [SpecStep("Withdraw", w)]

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
            try #require(scanWaiters[w] != nil)
            h.export.endLibraryCopy(lease)
            writers[w]?.phase = "saved"
            writers[w]?.lease = "claimed"
            let savedState = state
            writers[w]?.phase = "started"
            writers[w]?.started = observedRevision
            writers[w]?.seen = []
            return [SpecStep("Save", w, state: savedState), SpecStep("StartScan", w)]

        case .refuse(let w):
            let lease = leases[w]!, waiter = saveWaiters.removeValue(forKey: w)!
            try #require(lease.isRevoked)
            nextScanWriters.append(w)
            waiter.resolve(.failure(.canceled))
            await drain(16)
            try #require(scanWaiters[w] != nil)
            h.export.endLibraryCopy(lease)
            writers[w]?.phase = "saved"
            let refusedState = state
            writers[w]?.phase = "started"
            writers[w]?.started = observedRevision
            writers[w]?.seen = []
            return [SpecStep("Refuse", w, state: refusedState), SpecStep("StartScan", w)]

        case .fail(let w):
            let lease = leases[w]!, waiter = saveWaiters.removeValue(forKey: w)!
            try #require(ExportCoordinator.libraryCopyFailure(LibraryStoreError.writeFailed(.diskFull)) == .diskFull)
            nextScanWriters.append(w)
            waiter.resolve(.failure(.writeFailed(.diskFull)))
            await drain(16)
            try #require(scanWaiters[w] != nil)
            h.export.endLibraryCopy(lease)
            writers[w]?.phase = "saved"
            writers[w]?.lease = "failed"
            let failedState = state
            writers[w]?.phase = "started"
            writers[w]?.started = observedRevision
            writers[w]?.seen = []
            return [SpecStep("Fail", w, state: failedState), SpecStep("StartScan", w)]

        case .startScan(let w):
            writers[w]?.phase = "started"
            writers[w]?.started = observedRevision
            writers[w]?.seen = []
            return [SpecStep("StartScan", w)]

        case .readFolder(let w):
            writers[w]?.phase = "read"
            writers[w]?.seen = disk
            return [SpecStep("ReadFolder", w)]

        case .finishScan(let w):
            let ws = writers[w]!, waiter = scanWaiters.removeValue(forKey: w)!
            let items = ws.seen.sorted().map { name in
                LibraryItem(
                    relativePath: "\(name).png", filename: "\(name).png", folderName: nil,
                    createdAt: Date(timeIntervalSince1970: 10), byteCount: 1)
            }
            if ws.started == observedRevision {
                waiter.resolve((currentRootID, items, LibraryStore.ScanIdentities()))
                let err = await archiveTasks.removeValue(forKey: w)?.value ?? nil
                switch ws.lease {
                case "claimed": try #require(err == nil)
                case "revoked": try #require(err == .canceled)
                case "failed", "reported": try #require(err == .writeFailed(.diskFull))
                default: break
                }
                try #require(observedListed == ws.seen)
                writers[w]?.phase = "idle"
                writers[w]?.started = 0
                writers[w]?.seen = []
                if ws.lease == "failed" { writers[w]?.lease = "reported" }
            } else {
                nextScanWriters.append(w)
                waiter.resolve((currentRootID, items, LibraryStore.ScanIdentities()))
                await drain(16)
                try #require(scanWaiters[w] != nil)
                writers[w]?.phase = "saved"
                let retryState = state
                writers[w]?.phase = "started"
                writers[w]?.started = observedRevision
                writers[w]?.seen = []
                return [SpecStep("FinishScan", w, state: retryState), SpecStep("StartScan", w)]
            }
            return [SpecStep("FinishScan", w)]

        case .adopt(let w):
            let waiter = scanWaiters.removeValue(forKey: w)!
            reloads += 1
            let otherID = currentRootID == rootID1 ? rootID2 : rootID1
            currentRootID = otherID
            nextScanWriters.append(w)
            waiter.resolve((otherID, [], LibraryStore.ScanIdentities()))
            await drain(16)
            try #require(observedListed.isEmpty && scanWaiters[w] != nil)
            writers[w]?.phase = "saved"
            let adoptState = state
            writers[w]?.phase = "started"
            writers[w]?.started = observedRevision
            writers[w]?.seen = []
            return [SpecStep("Adopt", w, state: adoptState), SpecStep("StartScan", w)]

        case .reload(let removed):
            reloads += 1
            if let removed { disk.remove(removed) }
            model.reload(root: rootA)
            try #require(observedListed == disk)
            return [SpecStep("Next")]

        case .again:
            for task in archiveTasks.values { task.cancel() }
            archiveTasks.removeAll()
            saveWaiters.removeAll()
            scanWaiters.removeAll()
            nextScanWriters.removeAll()
            leases.removeAll()
            docIDs.removeAll()
            disk.removeAll()
            withdrawn.removeAll()
            unused = Set(Self.allFiles)
            reloads = 0
            writers = ["w1": WriterState(), "w2": WriterState()]
            let otherID = currentRootID == rootID1 ? rootID2 : rootID1
            currentRootID = otherID
            model.reload(root: rootA)
            baselineRevision = model.currentRevision
            return [SpecStep("Again")]
        }
    }
}
