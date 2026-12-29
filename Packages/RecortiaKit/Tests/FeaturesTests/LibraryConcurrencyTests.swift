import CoreGraphics
import Domain
import Foundation
import ImageIO
import MacPlatform
import Testing
import UniformTypeIdentifiers

@testable import Features

@Suite("LibraryModel thumbnail concurrency and cancellation")
@MainActor
struct LibraryConcurrencyTests {
    private static func makePNG(width: Int, height: Int) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.setFillColor(red: 0.12, green: 0.47, blue: 0.82, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @Test("Bounded 4-slot queue enforces peak concurrency, handles queued/active cancellations, and reuses all 4 slots")
    func controlledQueueAndCancellationReuseAllSlots() async throws {
        let root = URL(fileURLWithPath: "/tmp/recortia-lib-controlled")
        let rootID = LibraryStore.RootIdentity(device: 1, inode: 77, birthSeconds: 1, birthNanoseconds: 0)
        let items = (0..<12).map { index in
            LibraryItem(
                relativePath: "shot-\(index).png", filename: "shot-\(index).png", folderName: nil,
                createdAt: Date(timeIntervalSince1970: Double(index)), byteCount: 100)
        }
        let sample = try #require(makeImage(width: 4, height: 4))
        final class GateBox: @unchecked Sendable {
            let lock = NSLock()
            var gates: [String: Pending<CGImage?>] = [:]
            var active = 0
            var peakActive = 0
            var started: [String] = []
        }
        let box = GateBox()
        let ops = LibraryModel.LibraryOperations(
            rootIdentity: { _ in rootID },
            save: { _, _, _, _, _ in .failure(.canceled) },
            scanSync: { _, next in (rootID, items, next) },
            scanAsync: { _, next in (rootID, items, next) },
            loadThumbnail: { item, _ in
                let gate = box.lock.withLock { () -> Pending<CGImage?> in
                    let g = box.gates[item.filename] ?? Pending<CGImage?>()
                    box.gates[item.filename] = g
                    box.active += 1
                    box.peakActive = max(box.peakActive, box.active)
                    box.started.append(item.filename)
                    return g
                }
                let out = await gate.wait()
                box.lock.withLock { box.active -= 1 }
                return out
            })
        let model = LibraryModel(operations: ops)
        model.reload(root: root)

        // Start 4 active loads and verify they all enter the loader concurrently.
        let activeTasks = (0..<4).map { idx in Task { await model.loadThumbnail(for: items[idx], in: root) } }
        await waitFor("4 active thumbnail waiters") {
            box.lock.withLock { box.active == 4 }
                && (0..<4).allSatisfy { idx in box.lock.withLock { box.gates["shot-\(idx).png"] }?.waiterCount == 1 }
        }
        #expect(box.lock.withLock { box.active == 4 && box.peakActive == 4 })

        // Enqueue 4 more callers; none may enter until a slot frees.
        let queuedTasks = (4..<8).map { idx in Task { await model.loadThumbnail(for: items[idx], in: root) } }
        await drain(16)
        #expect(box.lock.withLock { box.active == 4 && box.peakActive == 4 && box.started.count == 4 })

        // Cancel 2 queued callers and 2 active callers separately.
        queuedTasks[0].cancel()
        queuedTasks[1].cancel()
        activeTasks[0].cancel()
        activeTasks[1].cancel()
        await drain(16)

        // Resolve the 4 active gates; the 2 non-cancelled queued callers (6 and 7) must take the freed slots.
        for idx in 0..<4 {
            let gate = try #require(box.lock.withLock { box.gates["shot-\(idx).png"] })
            try #require(gate.resolve(sample))
        }
        await waitFor("2 uncancelled queued callers promoted") {
            [6, 7].allSatisfy { idx in box.lock.withLock { box.gates["shot-\(idx).png"] }?.waiterCount == 1 }
        }
        #expect(box.lock.withLock { box.gates["shot-4.png"] == nil && box.gates["shot-5.png"] == nil })
        #expect(box.lock.withLock { box.peakActive == 4 })
        #expect(await activeTasks[0].value == nil)
        #expect(await activeTasks[1].value == nil)
        #expect(await activeTasks[2].value != nil)
        #expect(await activeTasks[3].value != nil)
        #expect(await queuedTasks[0].value == nil)
        #expect(await queuedTasks[1].value == nil)

        for idx in [6, 7] {
            let gate = try #require(box.lock.withLock { box.gates["shot-\(idx).png"] })
            try #require(gate.resolve(sample))
        }
        #expect(await queuedTasks[2].value != nil)
        #expect(await queuedTasks[3].value != nil)
        #expect(box.lock.withLock { box.active == 0 && box.peakActive == 4 })

        // Reuse all 4 slots simultaneously with items 8..11.
        let reuseTasks = (8..<12).map { idx in Task { await model.loadThumbnail(for: items[idx], in: root) } }
        await waitFor("4 reused thumbnail waiters") {
            box.lock.withLock { box.active == 4 }
                && (8..<12).allSatisfy { idx in box.lock.withLock { box.gates["shot-\(idx).png"] }?.waiterCount == 1 }
        }
        #expect(box.lock.withLock { box.active == 4 && box.peakActive == 4 })
        for idx in 8..<12 {
            let gate = try #require(box.lock.withLock { box.gates["shot-\(idx).png"] })
            try #require(gate.resolve(sample))
        }
        for task in reuseTasks { #expect(await task.value != nil) }
        #expect(box.lock.withLock { box.active == 0 && box.peakActive == 4 })
    }

    @Test("clearThumbnails rejects late results for both initiating and coalesced callers")
    func coalescedCallerRespectsGenerationInvalidation() async throws {
        let root = URL(fileURLWithPath: "/tmp/recortia-lib-coalesce")
        let rootID = LibraryStore.RootIdentity(device: 1, inode: 88, birthSeconds: 1, birthNanoseconds: 0)
        let item = LibraryItem(
            relativePath: "shared.png", filename: "shared.png", folderName: nil,
            createdAt: Date(timeIntervalSince1970: 10), byteCount: 64)
        let sample = try #require(makeImage(width: 4, height: 4))
        let gate = Pending<CGImage?>()
        let ops = LibraryModel.LibraryOperations(
            rootIdentity: { _ in rootID },
            save: { _, _, _, _, _ in .failure(.canceled) },
            scanSync: { _, next in (rootID, [item], next) },
            scanAsync: { _, next in (rootID, [item], next) },
            loadThumbnail: { _, _ in await gate.wait() })
        let model = LibraryModel(operations: ops)
        model.reload(root: root)

        let first = Task { await model.loadThumbnail(for: item, in: root) }
        await waitFor("first thumbnail waiting") { gate.waiterCount == 1 }
        let second = Task { await model.loadThumbnail(for: item, in: root) }
        await drain(12)

        model.clearThumbnails()
        try #require(gate.resolve(sample))

        #expect(await first.value == nil)
        #expect(await second.value == nil)
        #expect(model.cachedThumbnailCount == 0)
    }

    @Test("reloadOffMain blocks stale destructive and export actions until the fresh scan applies")
    func reloadOffMainBlocksStaleActionsDuringSameNameReplacement() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-lib-reload-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("shot.png")
        let pdfDest = root.appendingPathComponent("out.pdf")
        let stitchDest = root.appendingPathComponent("stitch.png")
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let now = oldDate.addingTimeInterval(10 * 86_400)
        try Self.makePNG(width: 40, height: 30).write(to: fileURL)
        try FileManager.default.setAttributes(
            [.creationDate: oldDate, .modificationDate: oldDate], ofItemAtPath: fileURL.path)

        let store = LibraryStore()
        let rootID = try #require(store.rootIdentity(at: root))
        let scanGate = Pending<LibraryModel.Scan?>()
        var savedIdentities = LibraryStore.ScanIdentities()
        let ops = LibraryModel.LibraryOperations(
            rootIdentity: { store.rootIdentity(at: $0) },
            save: { _, _, _, _, _ in .failure(.canceled) },
            scanSync: { dir, identities in
                var next = identities
                guard let scanned = try? store.scan(root: dir, identities: &next) else { return nil }
                savedIdentities = next
                return (store.rootIdentity(at: dir), scanned, next)
            },
            scanAsync: { _, _ in await scanGate.wait() },
            loadThumbnail: { _, _ in nil })
        let model = LibraryModel(operations: ops)
        model.reload(root: root)
        let oldItem = try #require(model.items.first)
        #expect(!model.isReloading)

        // Replace shot.png atomically with a fresh capture while a reload scan is suspended.
        try Self.makePNG(width: 60, height: 40).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.creationDate: now, .modificationDate: now], ofItemAtPath: fileURL.path)

        let reloadTask = Task { await model.reloadOffMain(root: root) }
        await waitFor("scanAsync suspended") { scanGate.waiterCount == 1 }
        #expect(model.isReloading)
        #expect(!model.canUndoTrash && !model.canStitchSelection)

        model.trashOlderThan(.sevenDays, in: root, now: now)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(model.undoStack.isEmpty)

        model.trashItems([oldItem], in: root)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(model.undoStack.isEmpty)

        #expect(await model.exportPDF([oldItem], in: root, to: pdfDest) == false)
        #expect(await model.stitchSelected([oldItem, oldItem], in: root, to: stitchDest) == false)

        var nextIdentities = savedIdentities
        let freshItems = try store.scan(root: root, identities: &nextIdentities)
        try #require(scanGate.resolve((rootID, freshItems, nextIdentities)))
        await reloadTask.value

        #expect(!model.isReloading)
        #expect(model.items.count == 1)
        #expect(model.items[0].id != oldItem.id)

        // After the fresh scan lands, cleanup sees the replacement's current date and keeps it.
        model.trashOlderThan(.sevenDays, in: root, now: now)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(model.items.count == 1)
    }

    @Test("Real-disk thumbnail loads succeed and reload after clearThumbnails")
    func diskSmokeLoadAndClear() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-lib-conc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LibraryStore()
        let png = try Self.makePNG(width: 400, height: 240)
        for i in 0..<4 {
            let snap = ShareSnapshot(
                documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 400, height: 240), bytes: png,
                filename: ExportName(literal: "shot-\(i).png"))
            _ = try store.save(snap, in: root, appName: nil, organizeByApp: false)
        }

        let model = LibraryModel()
        model.reload(root: root)
        #expect(model.items.count == 4)
        let results = await withTaskGroup(of: Bool.self) { group in
            for item in model.items {
                group.addTask { await model.loadThumbnail(for: item, in: root) != nil }
            }
            var ok = 0
            for await loaded in group where loaded { ok += 1 }
            return ok
        }
        #expect(results == 4)

        model.clearThumbnails()
        #expect(model.cachedThumbnailCount == 0)
        let reloaded = await model.loadThumbnail(for: model.items[0], in: root)
        #expect(reloaded != nil)
        #expect(model.cachedThumbnailCount == 1)
    }
}
