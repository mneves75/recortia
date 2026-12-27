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

    private struct Boom: Error {}

    private var harness = EditorHarness()
    private var mode = "idle"
    private var screenLocked = false
    private var exportWaiter = "none"
    private var keptAtClose = "none"
    private var lastOpenMode = "idle"
    private var textCoverIntact = true
    private var pendingAuto: Pending<Void>?
    private var pendingText: Pending<Void>?
    private var batchTask: Task<[ExportOutcome], Never>?
    private var model: EditorModel?

    var state: [String: AnyHashable] {
        [
            "mode": mode,
            "screenLocked": screenLocked,
            "exportWaiter": exportWaiter,
            "keptAtClose": keptAtClose,
            "lastOpenMode": lastOpenMode,
            "textCoverIntact": textCoverIntact,
        ]
    }

    var place: AnyHashable {
        [mode, screenLocked, exportWaiter, keptAtClose, lastOpenMode, textCoverIntact] as [AnyHashable]
    }

    var moves: [Move] {
        switch mode {
        case "idle":
            return [.startAuto, .startTextOnly, .requestManualExport, .close]
        case "runningAuto":
            var out: [Move] = [.autoLanded, .autoFail, .lock, .close]
            if exportWaiter == "none" { out = [.requestExportWait, .requestManualExport] + out }
            return out
        case "runningTextOnly":
            return [.requestManualExport, .textLinesLanded, .textKeepCover, .lock, .close]
        case "done":
            return [.startTextOnly, .requestManualExport, .close]
        case "failed":
            return [.requestManualExport, .close]
        case "closed":
            return [.again]
        default:
            return []
        }
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        switch move {
        case .startAuto:
            let p = Pending<Void>()
            pendingAuto = p
            harness = EditorHarness()
            harness.sensitiveText.pending = p
            harness.sensitiveText.regions = []
            harness.sensitiveText.error = nil
            let m = EditorModel(
                session: EditorFixtures.session(), environment: harness.model.environment, autoRedacts: true)
            model = m
            await drain(16)
            try #require(m.isMaskingPending && m.autoRedaction == AutoRedaction.pending && !m.isKeptOnClose)
            mode = "runningAuto"
            screenLocked = false
            exportWaiter = "none"
            return [SpecStep("StartAuto")]

        case .startTextOnly:
            let p = Pending<Void>()
            pendingText = p
            if model == nil {
                harness = EditorHarness()
                model = EditorModel(
                    session: EditorFixtures.session(), environment: harness.model.environment, autoRedacts: false)
            }
            let m = model!
            harness.sensitiveText.pending = p
            harness.sensitiveText.error = nil
            harness.sensitiveText.lines = []
            m.setRedactsTextOnly(true)
            let created = m.addTextRedaction(covering: Rect(x: 0, y: 0, width: 6, height: 6))
            try #require(created != nil && m.isMaskingPending && m.document.masks.count >= 1)
            await drain(16)
            mode = "runningTextOnly"
            screenLocked = false
            exportWaiter = "none"
            textCoverIntact = true
            return [SpecStep("StartTextOnly")]

        case .requestExportWait:
            guard let m = model else { return [] }
            let plan = harness.export.automaticExportPlan()
            batchTask = Task { await m.runAutomaticExports(plan) }
            await drain(16)
            exportWaiter = "waiting"
            return [SpecStep("RequestExportWait")]

        case .requestManualExport:
            if model == nil {
                harness = EditorHarness()
                model = EditorModel(
                    session: EditorFixtures.session(), environment: harness.model.environment, autoRedacts: false)
            }
            let m = model!
            if mode == "runningAuto" || mode == "runningTextOnly" {
                let outcome = await m.export(.copy)
                try #require(outcome == .failed(.maskingUnfinished))
                exportWaiter = "refused"
            } else {
                try #require(!m.isMaskingPending)
                exportWaiter = "admitted"
            }
            return [SpecStep("RequestManualExport")]

        case .autoLanded:
            guard let m = model, let p = pendingAuto else { return [] }
            pendingAuto = nil
            harness.sensitiveText.regions = []
            harness.sensitiveText.error = nil
            p.resolve(())
            await drain(24)
            if let task = batchTask {
                _ = await task.value
                batchTask = nil
                exportWaiter = "admitted"
            }
            try #require(m.autoRedaction == .done && m.isKeptOnClose)
            mode = "done"
            return [SpecStep("AutoLanded")]

        case .autoFail:
            guard let m = model, let p = pendingAuto else { return [] }
            pendingAuto = nil
            harness.sensitiveText.error = Boom()
            p.resolve(())
            await drain(24)
            if let task = batchTask {
                let res = await task.value
                batchTask = nil
                try #require(res == [.failed(.maskingUnfinished)])
                exportWaiter = "refused"
            }
            try #require(m.autoRedaction == .failed && !m.isKeptOnClose)
            mode = "failed"
            return [SpecStep("AutoFail")]

        case .textLinesLanded:
            guard let m = model, let p = pendingText else { return [] }
            pendingText = nil
            harness.sensitiveText.lines = [PixelRect(x: 1, y: 1, width: 3, height: 2)]
            harness.sensitiveText.error = nil
            p.resolve(())
            await drain(24)
            try #require(!m.isMaskingPending && !m.document.masks.isEmpty)
            mode = "done"
            textCoverIntact = true
            return [SpecStep("TextLinesLanded")]

        case .textKeepCover:
            guard let m = model, let p = pendingText else { return [] }
            pendingText = nil
            let countBefore = m.document.masks.count
            harness.sensitiveText.lines = []
            harness.sensitiveText.error = nil
            p.resolve(())
            await drain(24)
            try #require(!m.isMaskingPending && m.document.masks.count == countBefore)
            mode = "done"
            textCoverIntact = true
            return [SpecStep("TextKeepCover")]

        case .lock:
            guard let m = model else { return [] }
            let wasAuto = mode == "runningAuto"
            let masksBefore = m.document.masks.count
            m.cancelRecognition()
            if wasAuto {
                // Automatic masking keeps running locally (EditorModel+Recognition.swift), while
                // the caller (AppModel.stopUnattendedWork) cancels any waiting automatic export.
                if let task = batchTask {
                    task.cancel()
                    _ = await task.value
                    batchTask = nil
                    exportWaiter = "refused"
                }
                try #require(m.autoRedaction == .pending && !m.isKeptOnClose)
            } else {
                pendingText = nil
                try #require(!m.isMaskingPending && m.document.masks.count == masksBefore)
                mode = "done"
                textCoverIntact = true
            }
            screenLocked = true
            return [SpecStep("Lock")]

        case .close:
            lastOpenMode = mode
            if let m = model {
                let kept = m.closeKeepingDocument()
                let shouldKeep = mode == "idle" || mode == "done"
                try #require((kept != nil) == shouldKeep)
                keptAtClose = shouldKeep ? "kept" : "dropped"
                model = nil
            } else {
                keptAtClose = "kept"
            }
            if let task = batchTask {
                _ = await task.value
                batchTask = nil
                exportWaiter = "refused"
            }
            pendingAuto = nil
            pendingText = nil
            mode = "closed"
            textCoverIntact = true
            return [SpecStep("Close")]

        case .again:
            mode = "idle"
            screenLocked = false
            exportWaiter = "none"
            keptAtClose = "none"
            lastOpenMode = "idle"
            textCoverIntact = true
            return [SpecStep("Again")]
        }
    }
}
