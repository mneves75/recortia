import Domain
import Foundation
import Testing

@testable import Features

@Suite("EditorModel follows EditorMaskingLifecycle.tla (FR-06, RED-03)")
@MainActor
struct EditorMaskingConformanceTests {
    @Test("Auto-redaction, text-only redaction, lock, export admission, and close follow EditorMaskingLifecycle.tla")
    func maskingLifecycle() async throws {
        try await SpecTrace.explore(
            MaskingRun(), against: "EditorMaskingLifecycle",
            actions: [
                "StartAuto", "StartTextOnly", "RequestExportWait", "RequestManualExport",
                "AutoLanded", "AutoFail", "TextLinesLanded", "TextKeepCover",
                "Lock", "Close", "Again",
            ])
    }
}

@MainActor
private final class MaskingRun: SpecSystem {
    enum Move: Hashable {
        case startAuto, startTextOnly, requestExportWait, requestManualExport
        case autoLanded, autoFail, textLinesLanded, textKeepCover, lock, close, again
    }

    private enum AutoPhase: String, Hashable { case none, running, done, failed }
    private enum WaiterState: String, Hashable { case none, waiting, admitted, refused }
    private enum CloseKept: String, Hashable { case none, kept, dropped }

    private struct Boom: Error {}

    private static let coverRect = Rect<DocumentSpace>(x: 0, y: 0, width: 6, height: 6)
    private static let expectedSourceArea = PixelRect(x: 0, y: 0, width: 6, height: 6)
    private static let expectedLine = PixelRect(x: 1, y: 1, width: 3, height: 2)

    private var harness = EditorHarness()
    private var screenLocked = false
    private var exportWaiter: WaiterState = .none
    private var keptAtClose: CloseKept = .none
    private var closedAuto: AutoPhase = .none
    private var closedTextRunning = false
    private var textCoverIntact = true
    private var pendingAuto: Pending<Void>?
    private var pendingText: Pending<Void>?
    private var textAssetID: AssetID?
    private var textCoverMaskID: MaskID?
    private var batchTask: Task<[ExportOutcome], Never>?
    private var model: EditorModel?

    private var observedAuto: AutoPhase {
        guard let m = model else { return closedAuto }
        switch m.autoRedaction {
        case .off: return .none
        case .pending: return .running
        case .done: return .done
        case .failed: return .failed
        }
    }

    private var observedTextRunning: Bool {
        guard let m = model else { return false }
        return m.textRedaction != nil
    }

    private var observedClosed: Bool {
        model?.isClosed ?? (keptAtClose != .none)
    }

    private var isPending: Bool { observedAuto == .running || observedTextRunning }

    var state: [String: AnyHashable] {
        [
            "autoState": observedAuto.rawValue,
            "textRunning": observedTextRunning,
            "closed": observedClosed,
            "screenLocked": screenLocked,
            "exportWaiter": exportWaiter.rawValue,
            "keptAtClose": keptAtClose.rawValue,
            "closedAuto": closedAuto.rawValue,
            "closedTextRunning": closedTextRunning,
            "textCoverIntact": textCoverIntact,
        ]
    }

    var place: AnyHashable {
        [
            observedAuto.rawValue, observedTextRunning, observedClosed, screenLocked,
            exportWaiter.rawValue, keptAtClose.rawValue, closedAuto.rawValue, closedTextRunning, textCoverIntact,
        ] as [AnyHashable]
    }

    var moves: [Move] {
        if observedClosed { return [.again] }
        var out: [Move] = []
        if observedAuto == .none && !observedTextRunning { out.append(.startAuto) }
        if !isPending { out.append(.startTextOnly) }
        if observedAuto == .running && exportWaiter == .none { out.append(.requestExportWait) }
        out.append(.requestManualExport)
        if observedAuto == .running && !observedTextRunning {
            out.append(.autoLanded)
            out.append(.autoFail)
        }
        if observedTextRunning {
            out.append(.textLinesLanded)
            out.append(.textKeepCover)
        }
        if isPending { out.append(.lock) }
        out.append(.close)
        return out
    }

    private static func maskCovers(_ pixelRect: PixelRect, in masks: [SecureMask], assetID: AssetID) -> Bool {
        let docRect = pixelRect.asRect
        return masks.contains { mask in
            guard mask.fill.isOpaque else { return false }
            let coversDoc =
                mask.outputRect.minX <= docRect.minX && mask.outputRect.minY <= docRect.minY
                && mask.outputRect.maxX >= docRect.maxX && mask.outputRect.maxY >= docRect.maxY
            let coversSource =
                mask.sourceRegions[assetID]?.contains {
                    $0.x <= pixelRect.x && $0.y <= pixelRect.y
                        && $0.maxX >= pixelRect.maxX && $0.maxY >= pixelRect.maxY
                } == true
            return coversDoc && coversSource
        }
    }

    private func ensureOpenModel() -> EditorModel {
        if let model { return model }
        harness = EditorHarness()
        let m = EditorModel(
            session: EditorFixtures.session(), environment: harness.model.environment, autoRedacts: false)
        model = m
        return m
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        switch move {
        case .startAuto:
            let p = Pending<Void>()
            pendingAuto = p
            harness = EditorHarness()
            harness.settings.update { $0.autoCopy = true }
            harness.sensitiveText.pending = p
            harness.sensitiveText.regions = []
            harness.sensitiveText.error = nil
            let m = EditorModel(
                session: EditorFixtures.session(), environment: harness.model.environment, autoRedacts: true)
            model = m
            await waitFor("auto pending waiter") { p.waiterCount == 1 }
            try #require(m.isMaskingPending && m.autoRedaction == .pending && !m.isKeptOnClose)
            screenLocked = false
            exportWaiter = .none
            return [SpecStep("StartAuto")]

        case .startTextOnly:
            let p = Pending<Void>()
            pendingText = p
            let m = ensureOpenModel()
            harness.sensitiveText.pending = p
            harness.sensitiveText.error = nil
            harness.sensitiveText.lines = []
            m.setRedactsTextOnly(true)
            let created = m.addTextRedaction(covering: Self.coverRect)
            guard case .mask(let maskID) = created,
                let cover = m.document.masks.first(where: { $0.id == maskID }),
                let assetID = cover.sourceRegions.keys.first
            else {
                Issue.record("expected created text-only cover mask")
                return []
            }
            textAssetID = assetID
            textCoverMaskID = maskID
            try #require(Self.maskCovers(Self.expectedSourceArea, in: m.document.masks, assetID: assetID))
            try #require(m.isMaskingPending && m.textRedaction != nil)
            await waitFor("text pending waiter") { p.waiterCount == 1 }
            screenLocked = false
            exportWaiter = .none
            textCoverIntact = Self.maskCovers(Self.expectedSourceArea, in: [cover], assetID: assetID)
            return [SpecStep("StartTextOnly")]

        case .requestExportWait:
            guard let m = model else { return [] }
            let plan = harness.export.automaticExportPlan()
            try #require(!plan.isEmpty)
            let writesBefore = harness.clipboard.writes.count
            batchTask = Task { await m.runAutomaticExports(plan) }
            await drain(16)
            try #require(harness.clipboard.writes.count == writesBefore)
            exportWaiter = .waiting
            return [SpecStep("RequestExportWait")]

        case .requestManualExport:
            let m = ensureOpenModel()
            let wasPending = m.isMaskingPending
            let writesBefore = harness.clipboard.writes.count
            let outcome = await m.export(.copy)
            if wasPending {
                try #require(outcome == .failed(.maskingUnfinished))
                try #require(harness.clipboard.writes.count == writesBefore)
                exportWaiter = .refused
            } else {
                try #require(outcome.didWrite)
                try #require(harness.clipboard.writes.count == writesBefore + 1)
                exportWaiter = .admitted
            }
            return [SpecStep("RequestManualExport")]

        case .autoLanded:
            guard let m = model, let p = pendingAuto else { return [] }
            pendingAuto = nil
            harness.sensitiveText.regions = []
            harness.sensitiveText.error = nil
            try #require(p.resolve(()))
            await drain(24)
            if let task = batchTask {
                let res = await task.value
                batchTask = nil
                try #require(!res.isEmpty && res.allSatisfy(\.didWrite))
                if exportWaiter == .waiting { exportWaiter = .admitted }
            }
            try #require(m.autoRedaction == .done && m.isKeptOnClose)
            return [SpecStep("AutoLanded")]

        case .autoFail:
            guard let m = model, let p = pendingAuto else { return [] }
            pendingAuto = nil
            harness.sensitiveText.error = Boom()
            try #require(p.resolve(()))
            await drain(24)
            if let task = batchTask {
                let res = await task.value
                batchTask = nil
                try #require(res == [.failed(.maskingUnfinished)])
                if exportWaiter == .waiting { exportWaiter = .refused }
            }
            try #require(m.autoRedaction == .failed && !m.isKeptOnClose)
            return [SpecStep("AutoFail")]

        case .textLinesLanded:
            guard let m = model, let p = pendingText, let assetID = textAssetID, let coverID = textCoverMaskID else {
                return []
            }
            pendingText = nil
            textCoverMaskID = nil
            harness.sensitiveText.lines = [Self.expectedLine]
            harness.sensitiveText.error = nil
            try #require(p.resolve(()))
            await waitFor("text redaction settled") { !m.isMaskingPending }
            await drain(4)
            try #require(!m.document.masks.contains { $0.id == coverID })
            try #require(m.notice == .textLinesCovered(1))
            let expectedLineDocRect = Rect<DocumentSpace>(
                x: Double(Self.expectedLine.x), y: Double(Self.expectedLine.y),
                width: Double(Self.expectedLine.width), height: Double(Self.expectedLine.height))
            try #require(m.selection.count == 1)
            guard case .mask(let selectedID) = m.selection.first else {
                Issue.record("expected selected replacement line mask, got \(m.selection)")
                return []
            }
            let lineMask = try #require(m.document.masks.first { $0.id == selectedID })
            try #require(
                lineMask.id != coverID && lineMask.outputRect == expectedLineDocRect
                    && Self.maskCovers(Self.expectedLine, in: [lineMask], assetID: assetID))
            textCoverIntact = true
            return [SpecStep("TextLinesLanded")]

        case .textKeepCover:
            guard let m = model, let p = pendingText, let assetID = textAssetID, let coverID = textCoverMaskID else {
                return []
            }
            pendingText = nil
            textCoverMaskID = nil
            harness.sensitiveText.lines = []
            harness.sensitiveText.error = nil
            try #require(p.resolve(()))
            await waitFor("text redaction settled") { !m.isMaskingPending }
            await drain(4)
            let cover = try #require(m.document.masks.first { $0.id == coverID })
            let covered = Self.maskCovers(Self.expectedSourceArea, in: [cover], assetID: assetID)
            try #require(covered && m.notice == .textRedactionKeptArea)
            textCoverIntact = covered
            return [SpecStep("TextKeepCover")]

        case .lock:
            guard let m = model else { return [] }
            let wasAuto = m.autoRedaction == .pending
            let wasText = m.textRedaction != nil
            m.cancelRecognition()
            if wasAuto {
                // Automatic masking finishes locally while caller cancels waiting automatic exports.
                if let task = batchTask {
                    task.cancel()
                    let res = await task.value
                    batchTask = nil
                    try #require(res.allSatisfy { !$0.didWrite })
                    if exportWaiter == .waiting { exportWaiter = .refused }
                }
                try #require(m.autoRedaction == .pending && !m.isKeptOnClose)
            }
            if wasText, let assetID = textAssetID, let coverID = textCoverMaskID {
                pendingText = nil
                textCoverMaskID = nil
                let cover = try #require(m.document.masks.first { $0.id == coverID })
                let covered = Self.maskCovers(Self.expectedSourceArea, in: [cover], assetID: assetID)
                try #require(m.textRedaction == nil && covered)
                textCoverIntact = covered
            }
            screenLocked = true
            return [SpecStep("Lock")]

        case .close:
            let m = ensureOpenModel()
            let preAuto = observedAuto
            let preText = observedTextRunning
            closedAuto = preAuto
            closedTextRunning = preText
            let kept = m.closeKeepingDocument()
            let shouldKeep = !preText && preAuto != .running && preAuto != .failed
            try #require((kept != nil) == shouldKeep)
            keptAtClose = kept != nil ? .kept : .dropped
            if let task = batchTask {
                let res = await task.value
                batchTask = nil
                try #require(res.allSatisfy { !$0.didWrite })
                if exportWaiter == .waiting { exportWaiter = .refused }
            }
            pendingAuto = nil
            pendingText = nil
            textAssetID = nil
            textCoverMaskID = nil
            textCoverIntact = true
            return [SpecStep("Close")]

        case .again:
            model = nil
            screenLocked = false
            exportWaiter = .none
            keptAtClose = .none
            closedAuto = .none
            closedTextRunning = false
            textCoverIntact = true
            textAssetID = nil
            textCoverMaskID = nil
            return [SpecStep("Again")]
        }
    }
}
