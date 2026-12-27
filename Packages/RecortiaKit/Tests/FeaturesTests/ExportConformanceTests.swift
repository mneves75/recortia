import Domain
import Foundation
import Imaging
import MacPlatform
import Synchronization
import Testing

@testable import Features

@Suite("ExportCoordinator follows ExportLifecycle.tla and DragOffer.tla (FR-07, EXP-02)")
@MainActor
struct ExportConformanceTests {
    @Test("Whatever happens to an export, and to whoever waits for one, is a step of the spec")
    func exports() async throws {
        try await SpecTrace.explore(
            ExportRun(), against: "ExportLifecycle",
            actions: [
                "Request", "Ask", "Answer", "Commit", "Collide", "Finish", "Fail", "Cancel", "Leave", "BeginBatch",
                "EndBatch", "Wait",
            ])
    }

    @Test("Whatever a receiver does with a dragged image, and when, is a step of the spec")
    func drags() async throws {
        try await SpecTrace.explore(
            DragRun(), against: "DragOffer",
            actions: ["Claim", "Write", "DocumentChanges", "Cancel", "End", "Report", "Again"])
    }
}

/// A save that asks where, and a capture's automatic copy and save. A Quick Actions thumbnail (`a`)
/// and an editor (`b`) wait for their turn.
@MainActor
private final class ExportRun: SpecSystem {
    enum Move: Hashable {
        case save, batch, refused, rendered(Bool), answer(Bool), written, collided, notWritten, cancel, wait(String)
    }

    /// What runs, and how far it is.
    private enum Job: Hashable {
        case save(isReplacing: Bool)
        case batch(isSaving: Bool)
    }

    private let h = EditorHarness()
    private let renders = Pending<Result<Void, ExportServiceError>>()
    private let writes = Pending<Void>()
    private let choices = Pending<URL?>()
    private let consents = Pending<Bool>()
    private let thumbnail: QuickActionsModel
    private let session = EditorFixtures.session()

    private var job: Job?
    private var isCanceled = false
    private var asleep: Set<String> = []
    private var outcome: ExportOutcome?

    private var export: ExportCoordinator { h.export }

    init() {
        h.exporter.pending = renders
        h.files.pending = writes
        h.folders.folder = URL(fileURLWithPath: "/tmp/recortia-tests")
        h.settings.update {
            $0.preferredSaveFolderBookmark = Data([1])
            $0.autoCopy = true
            $0.autoSave = true
            // Not the copy's format, so that each step of the batch renders.
            $0.defaultExportFormat = .jpeg
        }
        thumbnail = QuickActionsModel(
            export: h.export, pins: h.pins, renderer: h.renderer, assets: h.assets, folders: h.folders,
            settings: h.settings, clock: h.clock, textRecognition: h.recognizer, textClipboard: h.textClipboard)
    }

    private var isAtRest: Bool {
        renders.waiterCount + writes.waiterCount + choices.waiterCount + consents.waiterCount > 0
            || outcome != nil && asleep.isEmpty
    }

    private var phase: String {
        guard export.isBusy else { return "free" }
        if choices.waiterCount + consents.waiterCount > 0 { return "asking" }
        return export.state == .committing ? "committing" : "preparing"
    }

    var state: [String: AnyHashable] { ["phase": phase, "asleep": asleep.sorted()] }
    var place: AnyHashable { [state, job, isCanceled, consents.waiterCount > 0] as [AnyHashable?] }

    var moves: [Move] {
        guard let job else { return [.save, .batch, .cancel] }
        let moves: [Move] = [.refused, .cancel] + ["a", "b"].filter { !asleep.contains($0) }.map(Move.wait)
        switch phase {
        case "preparing": return moves + [.rendered(true), .rendered(false)]
        case "asking": return moves + [.answer(true), .answer(false)]
        default:
            if case .save = job { return moves + [.written, .collided, .notWritten] }
            return moves + [.written, .notWritten]
        }
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        switch move {
        case .save:
            job = .save(isReplacing: false)
            let dialogs = OptimizedSaveDialogs(
                chooseDestination: { [choices] _ in await choices.wait() },
                confirmReplacement: { [consents] _ in await consents.wait() })
            Task { [self] in outcome = await export.saveOptimized(session, using: dialogs) { [session] in session } }
            try await settle { isAtRest }
            return [SpecStep("Request")]
        case .batch:
            job = .batch(isSaving: false)
            let plan = export.automaticExportPlan()
            Task { [self] in
                outcome = await export.runAutomaticExports(plan, for: session) { [session] in session }.last
            }
            try await settle { isAtRest }
            return [SpecStep("BeginBatch"), SpecStep("Request")]
        case .refused:
            let answer = await export.export(.copy, session: session) { [session] in session }
            try #require(answer == .rejectedBusy)
            let batch = await export.runAutomaticExports(export.automaticExportPlan(), for: session) { nil }
            try #require(batch == [.failed(.busy)])
            return []
        case .cancel:
            let isNew = job != nil && !isCanceled
            export.cancel()
            isCanceled = job != nil
            return isNew ? [SpecStep("Cancel")] : []
        case .wait(let who):
            asleep.insert(who)
            sleep(who)
            await drain(16)
            return [SpecStep("Wait", who)]
        case .rendered(let ok): return try await rendered(ok)
        case .answer(let yes): return try await answer(yes)
        case .collided:
            h.files.error = .destinationExists
            try await write()
            guard job == .save(isReplacing: false) else { return try end([], SpecStep("Finish", false)) }
            if isCanceled { return try end([SpecStep("Collide")], SpecStep("Fail")) }
            return [SpecStep("Collide"), SpecStep("Ask")]
        case .written, .notWritten:
            h.files.error = move == .written ? nil : .diskFull
            try await write()
            return try end([], SpecStep("Finish", move == .written))
        }
    }

    private func write() async throws {
        writes.resolve(())
        try await settle { isAtRest }
    }

    private func rendered(_ ok: Bool) async throws -> [SpecStep] {
        let copies = h.clipboard.writes.count
        renders.resolve(ok ? .success(()) : .failure(ExportServiceError(.renderFailed)))
        try await settle { isAtRest }
        guard case .batch(let isSaving) = job else {
            return ok && !isCanceled ? [SpecStep("Ask")] : try end([], SpecStep("Fail"))
        }
        if isSaving { return ok && !isCanceled ? [SpecStep("Commit")] : try end([], SpecStep("Fail")) }
        if isCanceled { return try end([], SpecStep("Fail")) }
        // The copy is over and the save has begun, so whoever woke up in between sleeps again.
        job = .batch(isSaving: true)
        let isCopied = h.clipboard.writes.count > copies
        let copy =
            ok ? [SpecStep("Commit"), SpecStep("Finish", true, state: ["written": isCopied])] : [SpecStep("Fail")]
        return copy + [SpecStep("Leave"), SpecStep("Request")] + asleep.sorted().map { SpecStep("Wait", $0) }
    }

    private func answer(_ yes: Bool) async throws -> [SpecStep] {
        if consents.waiterCount > 0 {
            job = .save(isReplacing: true)
            consents.resolve(yes)
        } else {
            choices.resolve(yes ? URL(fileURLWithPath: "/tmp/recortia-tests/save.png") : nil)
        }
        try await settle { isAtRest }
        h.files.existing = []
        let answer = SpecStep("Answer", yes)
        return yes && !isCanceled ? [answer, SpecStep("Commit")] : try end([answer], SpecStep("Fail"))
    }

    /// The export is over: checks what the person reads about it, and lets the next one in.
    private func end(_ steps: [SpecStep], _ last: SpecStep) throws -> [SpecStep] {
        let report =
            switch try #require(outcome, "the export must be over") {
            case .alreadyCompleted: "already done"
            case .canceled: "canceled"
            case .failed: "failed"
            default: "done"
            }
        let ended = SpecStep(last.action, state: ["phase": "ended", "outcome": report])
        let last = last.params.isEmpty ? ended : SpecStep(last.action, last.params[0], state: ended.state)
        var steps = steps + [last, SpecStep("Leave")]
        if case .batch = job { steps.append(SpecStep("EndBatch")) }
        // Each of them has nothing left to do, because its upload was turned off meanwhile.
        let woken = wokenSinceLastExport
        wokenSinceLastExport = 0
        steps += (0..<woken).flatMap { _ in [SpecStep("BeginBatch"), SpecStep("EndBatch")] }
        (job, isCanceled, outcome) = (nil, false, nil)
        return steps
    }

    private var wokenSinceLastExport = 0

    private func sleep(_ who: String) {
        let plan = AutomaticExportPlan(
            copy: false, save: nil, saveFolderSelection: 0,
            upload: GitHubDestination(owner: "fixture", repository: "private-captures"), uploadConsentID: UUID())
        Task { [self] in
            let outcomes: [ExportOutcome]
            if who == "a" {
                outcomes = await thumbnail.schedulePresentation(EditorFixtures.session(), after: plan).value.exports
                thumbnail.dismiss()
            } else {
                outcomes = await h.model.runAutomaticExports(plan)
            }
            #expect(outcomes.isEmpty)
            asleep.remove(who)
            wokenSinceLastExport += 1
        }
    }
}

/// One drag after another, each with a receiver that writes the file on a thread of its own.
@MainActor
private final class DragRun: SpecSystem {
    enum Move: Hashable {
        case claim, write(Bool), change, cancel, again
        /// `changesNext`: the document changes before the app hears that the drag ended.
        case end(End, changesNext: Bool)
    }
    enum End: String, CaseIterable { case dropped, abandoned, failed, leftover }

    private let h: EditorHarness
    private let export: ExportCoordinator
    private let sink = HeldDragSink()
    private let session = EditorFixtures.session()

    private var receiver: Receiver?
    private var offer = "shown"
    private var isCanceled = false
    private var hasFile = false
    private var outcome: ExportOutcome?

    init() async throws {
        h = EditorHarness()
        export = ExportCoordinator(
            exporter: h.exporter, clipboard: h.clipboard, files: h.files, drag: sink, printer: h.printer,
            folders: h.folders, clock: h.clock, settings: h.settings)
        try await start()
    }

    private func start() async throws {
        Task { [self] in outcome = await export.export(.drag, session: session) { [session] in session } }
        try await settle { isAtRest }
    }

    private var isAtRest: Bool { outcome != nil || (offer == "shown" ? sink.isOffering : receiver != nil) }

    private var lease: ExportLease? { sink.lease }

    var state: [String: AnyHashable] {
        var state: [String: AnyHashable] = ["offer": offer, "file": hasFile]
        if receiver == nil, let lease {
            state["lease"] = lease.isCommitted ? "committed" : lease.isRevoked ? "revoked" : "active"
        }
        state["outcome"] =
            switch outcome {
            case nil: "none"
            case .dragged, .alreadyCompleted(.dragged): "dragged"
            case .failed(.staleDocument): "stale"
            case .failed(.diskFull): "failed"
            case .failed(.leftover): "leftover"
            case .canceled: "canceled"
            case let other?: "\(other)"
            }
        state["warned"] = !sink.leftovers.isEmpty
        return state
    }
    var place: AnyHashable { [state, receiver != nil, isCanceled, isWithdrawn] as [AnyHashable] }
    /// The document changed while the receiver was writing.
    private var isWithdrawn = false

    var moves: [Move] {
        var moves: [Move] = [.change, .cancel]
        moves += receiver == nil ? [.claim] : [.write(true), .write(false)]
        switch offer {
        case "shown":
            for how in End.allCases { moves += [.end(how, changesNext: false), .end(how, changesNext: true)] }
        case "reported": moves += [.again]
        default: break
        }
        return moves
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        switch move {
        case .claim:
            let receiver = Receiver(try #require(lease))
            guard await receiver.hasClaimed() else { return [] }
            self.receiver = receiver
            return [SpecStep("Claim")]
        case .write(let ok):
            await receiver?.write(ok)
            receiver = nil
            hasFile = ok
            isWithdrawn = false
            try await settle { isAtRest }
            return [SpecStep("Write", ok)] + report()
        case .change:
            let isShown = offer == "shown"
            export.invalidatePendingDrag(documentID: session.document.id)
            if isShown, receiver != nil { isWithdrawn = true }
            return isShown ? [SpecStep("DocumentChanges")] : []
        case .cancel:
            export.cancel()
            guard offer != "reported", !isCanceled else { return [] }
            isCanceled = true
            return [SpecStep("Cancel")]
        case .end(let how, let changesNext):
            offer = how.rawValue
            let step = SpecStep("End", offer)
            sink.end(how)
            if changesNext { export.invalidatePendingDrag(documentID: session.document.id) }
            try await settle { isAtRest }
            return [step] + report()
        case .again:
            (offer, isCanceled, isWithdrawn, hasFile, outcome) = ("shown", false, false, false, nil)
            sink.leftovers = []
            try await start()
            return [SpecStep("Again")]
        }
    }

    private func report() -> [SpecStep] {
        guard outcome != nil, offer != "reported" else { return [] }
        offer = "reported"
        return [SpecStep("Report")]
    }
}

@MainActor
private final class HeldDragSink: DragSinkService {
    private let ends = Pending<Result<DragDeliveryOutcome, SinkError>>()
    private(set) var lease: ExportLease?
    var isOffering: Bool { ends.waiterCount > 0 }

    func deliver(_ snapshot: ShareSnapshot, lease: ExportLease) async throws(SinkError) -> DragDeliveryOutcome {
        self.lease = lease
        return try await ends.wait().get()
    }
    /// The drag itself ends when the test says so.
    func dismiss() {}
    func end(_ how: DragRun.End) {
        lease?.revoke()
        switch how {
        case .dropped: ends.resolve(.success(.delivered))
        case .abandoned: ends.resolve(.success(.canceledByUser))
        case .failed: ends.resolve(.failure(.diskFull))
        case .leftover: ends.resolve(.failure(.leftover(name: "part.png")))
        }
    }
    var leftovers: [String] = []
    func reportLeftover(_ name: String) { leftovers.append(name) }
}

/// Whoever asked for the file. It claims the lease at once and writes when told.
private final class Receiver: Sendable {
    private enum Event { case claimed, ended }

    private let events: AsyncStream<Event>
    private let isWritten = Mutex(false)
    private let order = DispatchSemaphore(value: 0)

    init(_ lease: ExportLease) {
        let (events, news) = AsyncStream.makeStream(of: Event.self)
        self.events = events
        Thread.detachNewThread { [self] in
            _ = try? lease.whileValid {
                news.yield(.claimed)
                order.wait()
                if !isWritten.withLock({ $0 }) { throw TestError() }
            }
            news.yield(.ended)
            news.finish()
        }
    }

    func hasClaimed() async -> Bool { await events.first { _ in true } == .claimed }

    func write(_ ok: Bool) async {
        isWritten.withLock { $0 = ok }
        order.signal()
        _ = await events.first { $0 == .ended }
    }
}
