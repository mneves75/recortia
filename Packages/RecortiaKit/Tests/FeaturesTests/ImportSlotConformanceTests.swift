import Domain
import Foundation
import Testing

@testable import Features

@Suite("ImageImporter follows ImportSlot.tla (IO-01)")
@MainActor
struct ImportSlotConformanceTests {
    @Test("Whatever happens in any state the importer can reach is a step of the spec")
    func everyMoveFollowsTheSpec() async throws {
        try await SpecTrace.explore(
            try ImportRun(), against: "ImportSlot", actions: ["Admit", "GiveUp", "Start", "Cancel", "Finish"])
    }
}

/// Two callers of the real importer. Import 1 reads a file first; import 2 already has its bytes.
@MainActor
private final class ImportRun: SpecSystem {
    enum Move: Hashable {
        case admit(Int), admitUnreadable(Int), release(Int), start(Int), startCanceled(Int), cancel(Int)
        /// An admission that was given up or used already.
        case useOldAdmission
        case read, cannotRead, decode, cannotDecode
    }

    private let input = FakeImageInput()
    private let assets = FakeAssetService()
    private let reads = Pending<Void>()
    private let decodes = Pending<Void>()
    private let importer: ImageImporter
    private let file = URL(fileURLWithPath: "/tmp/recortia-tests/import.png")

    private var admissions: [Int: ImportAdmission] = [:]
    private var running: [Int: Task<Void, Never>] = [:]
    private var canceled: Set<Int> = []
    private var old: ImportAdmission
    private var delivered = false
    private var earlierImages = 0

    init() throws {
        input.pendingRead = reads
        assets.pendingImport = decodes
        importer = ImageImporter(input: input, assets: assets)
        old = try importer.admit { .droppedData(Data()) }
        importer.release(old)
    }

    private var images: Int { assets.imported.count - assets.released.count }

    var state: [String: AnyHashable] {
        [
            "taken": importer.isImporting, "admitted": admissions.keys.sorted(), "decoding": running.keys.sorted(),
            "canceled": canceled.sorted(), "delivered": delivered, "kept": images > earlierImages,
        ]
    }
    var place: AnyHashable { [state, ["isReading": reads.waiterCount > 0]] }

    var moves: [Move] {
        var moves =
            [.useOldAdmission]
            + [1, 2].flatMap { i -> [Move] in
                if admissions[i] != nil { return [.release(i), .start(i), .startCanceled(i)] }
                if running[i] != nil { return canceled.contains(i) ? [] : [.cancel(i)] }
                return [.admit(i), .admitUnreadable(i)]
            }
        if reads.waiterCount > 0 { moves += [.read, .cannotRead] }
        if decodes.waiterCount > 0 { moves += [.decode, .cannotDecode] }
        return moves
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        switch move {
        case .admit(let i): return try admit(i, isReadable: true) ? [SpecStep("Admit", i)] : []
        case .admitUnreadable(let i):
            return try admit(i, isReadable: false) ? [SpecStep("Admit", i), SpecStep("GiveUp", i)] : []
        case .release(let i):
            importer.release(try takeAdmission(i))
            return [SpecStep("GiveUp", i)]
        case .start(let i):
            await start(i, try takeAdmission(i))
            return [SpecStep("Start", i)]
        case .startCanceled(let i):
            await start(i, try takeAdmission(i), isCanceled: true)
            return [SpecStep("Start", i), SpecStep("Cancel", i), SpecStep("Finish", i, false)]
        case .cancel(let i):
            canceled.insert(i)
            running[i]?.cancel()
            return [SpecStep("Cancel", i)]
        case .useOldAdmission:
            let expected: ImportFailure = importer.isImporting ? .busy : .cancelled
            importer.release(old)
            await #expect(throws: expected) { _ = try await importer.importImage(old) }
            return []
        case .read, .cannotRead:
            input.files[file] = move == .read ? .success(Data([1])) : .failure(.unreadable)
            let goesOn = move == .read && !canceled.contains(1)
            await finish(reads)
            return goesOn ? [] : [SpecStep("Finish", 1, false)]
        case .decode, .cannotDecode:
            assets.importError = move == .decode ? nil : .corrupt
            let i = try #require(running.keys.first)
            await finish(decodes)
            return [SpecStep("Finish", i, move == .decode)]
        }
    }

    private func admit(_ i: Int, isReadable: Bool) throws -> Bool {
        let isFree = !importer.isImporting
        var wasRead = false
        var failure: ImportFailure?
        do throws(ImportFailure) {
            admissions[i] = try importer.admit { () throws(ImportFailure) in
                wasRead = true
                guard isReadable else { throw .unreadable }
                return i == 1 ? .file(file) : .droppedData(Data([2]))
            }
        } catch {
            failure = error
        }
        try #require(wasRead == isFree, "a busy importer must not read")
        try #require(failure == (!isFree ? .busy : isReadable ? nil : .unreadable))
        if isFree {
            delivered = false
            earlierImages = images
        }
        return isFree
    }

    private func takeAdmission(_ i: Int) throws -> ImportAdmission {
        let admission = admissions.removeValue(forKey: i)
        old = try #require(admission)
        return old
    }

    private func start(_ i: Int, _ admission: ImportAdmission, isCanceled: Bool = false) async {
        let task = Task { [self] in
            delivered = (try? await importer.importImage(admission)) != nil
            running[i] = nil
            canceled.remove(i)
        }
        running[i] = task
        if isCanceled {
            task.cancel()
            await task.value
        } else {
            await drain(8)
        }
    }

    private func finish(_ pending: Pending<Void>) async {
        pending.resolve(())
        await drain(8)
    }
}
