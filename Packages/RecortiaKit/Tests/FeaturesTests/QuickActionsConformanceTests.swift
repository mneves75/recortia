import CoreGraphics
import Domain
import Foundation
import Imaging
import Testing

@testable import Features

@Suite("QuickActionsModel follows QuickActionsLifecycle.tla (B-1, ADR-009)")
@MainActor
struct QuickActionsConformanceTests {
    @Test("Whatever happens to the thumbnail is a step of the spec")
    func everyMoveFollowsTheSpec() async throws {
        try await SpecTrace.explore(
            ThumbnailRun(), against: "QuickActionsLifecycle",
            actions: [
                "Capture", "Show", "Dismiss", "Expire", "OpenInEditor", "CloseEditor", "PointerMoves", "FocusMoves",
                "Start", "ClosePreview", "CancelText", "Finish",
            ])
    }
}

/// The thumbnail with an export, a text recognition and a large preview that answer when told.
@MainActor
private final class ThumbnailRun: SpecSystem {
    enum Kind: String, CaseIterable {
        case export, text, preview
    }

    enum Move: Hashable {
        case capture, show, dismiss, expire, wakeEarly, openInEditor
        case pointerMoves, focusMoves, closePreview, cancelText
        case start(Kind), finish(Kind, Bool)
    }

    private struct Running {
        let capture: Int
        var isWanted = true
    }

    private let h: QuickActionsHarness
    private let renderer = PreviewRenderer()
    private let recognizer = HeldRecognition()
    private let exports = Pending<Result<Void, ExportServiceError>>()
    private let clock = HandClock()
    private let model: QuickActionsModel

    private var captures: [DocumentSession] = []
    private var opened: Int?
    private var hasFocus = false
    private var running: [Kind: Running] = [:]
    /// What `start` began and has not returned.
    private var calls = 0
    private var isAtRest: Bool { calls <= Kind.allCases.map(held).reduce(0, +) }

    init() {
        h = QuickActionsHarness()
        h.exporter.pending = exports
        model = QuickActionsModel(
            export: h.export, pins: h.pins, renderer: renderer, assets: h.assets, folders: h.folders,
            settings: h.settings, clock: clock, textRecognition: recognizer, textClipboard: h.textClipboard)
        model.onOpenInEditor = { [weak self] in self?.opened = self?.number(of: $0) }
    }

    private func number(of session: DocumentSession) -> Int? {
        captures.lastIndex { $0.document.id == session.document.id }.map { $0 + 1 }
    }

    /// Only the newest two can still have pixels; an older one that has would be a leak of them.
    private var kept: [Int] {
        let released = Set(h.assets.released.suffix(8))
        return captures.indices.suffix(2).filter { released.isDisjoint(with: captures[$0].document.assets.keys) }
            .map { $0 + 1 }
    }

    var state: [String: AnyHashable] {
        [
            "capture": captures.count, "kept": kept, "editors": opened.map { [$0] } ?? [],
            "clipboard": h.textClipboard.writes.last.flatMap(Int.init) ?? 0,
            "s": [
                "phase": model.capture == nil ? "none" : model.isShown ? "shown" : "holding",
                "pointer": model.isPointerInside, "preview": model.expandedPreview != nil, "focus": hasFocus,
                "timer": clock.hasTimer,
            ] as [String: AnyHashable],
        ]
    }

    var place: AnyHashable {
        [state["s"], Kind.allCases.map { running[$0]?.isWanted }] as [AnyHashable?]
    }

    var moves: [Move] {
        var moves: [Move] = [.capture, .show, .dismiss, .expire, .wakeEarly, .openInEditor, .pointerMoves, .focusMoves]
        moves += [.closePreview, .cancelText] + Kind.allCases.map(Move.start)
        return moves
            + running.keys.sorted { $0.rawValue < $1.rawValue }.flatMap { [.finish($0, true), .finish($0, false)] }
    }

    func make(_ move: Move) async throws -> [SpecStep] {
        let steps = try await steps(of: move)
        // A timer that was stopped can still wake up, and must do nothing.
        clock.wake(canceled: true)
        await drain(8)
        if model.expandedPreview == nil { hasFocus = false }
        for kind in Kind.allCases { try #require(held(kind) == (running[kind] == nil ? 0 : 1), "\(kind)") }
        return steps
    }

    private func held(_ kind: Kind) -> Int {
        switch kind {
        case .export: exports.waiterCount
        case .text: recognizer.pending.waiterCount
        case .preview: renderer.large.waiterCount
        }
    }

    private func steps(of move: Move) async throws -> [SpecStep] {
        let phase = model.capture == nil ? "none" : model.isShown ? "shown" : "holding"
        switch move {
        case .capture:
            let session = EditorFixtures.session(width: 2000, height: 1000)
            captures.append(session)
            forget()
            let plan = AutomaticExportPlan(
                copy: false, save: nil, saveFolderSelection: 0, upload: nil, uploadConsentID: UUID())
            _ = model.schedulePresentation(session, after: plan)
            await drain(8)
            // The capture it replaced may still be rendering its thumbnail.
            if phase == "holding" { try answerThumbnail(expecting: 2) }
            return [SpecStep("Capture")]
        case .show:
            guard phase == "holding" else { return [] }
            try answerThumbnail(expecting: 1)
            return [SpecStep("Show")]
        case .dismiss:
            model.dismiss()
            guard phase != "none" else { return [] }
            if phase == "holding" { try answerThumbnail(expecting: 1) }
            forget()
            return [SpecStep("Dismiss")]
        case .expire:
            guard clock.hasTimer else { return [] }
            clock.pass(QuickActionsModel.timeout)
            clock.wake()
            forget()
            return [SpecStep("Expire")]
        case .wakeEarly:
            clock.wake()
            return []
        case .openInEditor:
            model.openInEditor()
            guard phase == "shown" else { return [] }
            await drain(8)
            forget()
            let seen: [String: Any] = ["kept": kept, "editors": opened.map { [$0] } ?? []]
            let capture = try #require(opened)
            captures[capture - 1].document.assets.keys.forEach(h.assets.release)
            opened = nil
            return [SpecStep("OpenInEditor", state: seen), SpecStep("CloseEditor")]
        case .pointerMoves:
            model.setPointerInside(!model.isPointerInside)
            return phase == "none" ? [] : [SpecStep("PointerMoves")]
        case .focusMoves:
            let isOpen = model.expandedPreview != nil
            model.setPreviewKey(!hasFocus)
            if isOpen { hasFocus.toggle() }
            return isOpen ? [SpecStep("FocusMoves")] : []
        case .closePreview:
            guard model.closePreview() else { return [] }
            running[.preview]?.isWanted = false
            return [SpecStep("ClosePreview")]
        case .cancelText:
            model.cancelTextCopy()
            guard running[.text]?.isWanted == true else { return [] }
            running[.text]?.isWanted = false
            return [SpecStep("CancelText")]
        case .start(let kind):
            let before = held(kind)
            recognizer.text = "\(captures.count)"
            calls += 1
            Task { [self] in
                switch kind {
                case .export: _ = await model.copy()
                case .text: _ = await model.copyText()
                case .preview: try? await model.openPreview()
                }
                calls -= 1
            }
            try await settle { isAtRest }
            guard held(kind) > before else { return [] }
            running[kind] = Running(capture: captures.count)
            return [SpecStep("Start", kind.rawValue)]
        case .finish(let kind, let ok):
            guard let task = running.removeValue(forKey: kind) else { return [] }
            let failure = ExportServiceError(.renderFailed)
            switch kind {
            case .export: exports.resolve(ok ? .success(()) : .failure(failure))
            case .text: recognizer.pending.resolve(ok)
            case .preview: renderer.large.resolve(ok)
            }
            try await settle { isAtRest }
            if kind == .export, ok, task.isWanted { forget() }
            return [SpecStep("Finish", kind.rawValue, ok)]
        }
    }

    /// The thumbnail is gone or holds another capture: nobody wants the answers any more.
    private func forget() {
        for kind in Kind.allCases { running[kind]?.isWanted = false }
    }

    private func answerThumbnail(expecting count: Int) throws {
        try #require(renderer.small.waiterCount == count)
        renderer.small.resolve(true)
    }
}

/// Renders the full image at once, and both previews when told.
@MainActor
private final class PreviewRenderer: RenderService {
    let small = Pending<Bool>()
    let large = Pending<Bool>()

    func render(_ document: Document, scale: Double) async throws -> CGImage {
        let isRendered = scale == 1 ? true : await (scale < 0.5 ? small : large).wait()
        guard isRendered, let image = makeImage() else { throw ExportServiceError(.renderFailed) }
        return image
    }
    func renderBase(_ document: Document, scale: Double) async throws -> CGImage {
        try await render(document, scale: scale)
    }
}

@MainActor
private final class HeldRecognition: TextRecognitionService {
    let pending = Pending<Bool>()
    var text = ""

    func supportedLanguages() async -> [Locale.Language] { [Locale.Language(identifier: "en-US")] }
    func recognize(_ image: CGImage, languages: [Locale.Language]) async throws -> OCRResult {
        let text = text
        guard await pending.wait() else { throw TestError() }
        return OCRResult(
            lines: [.init(text: text, confidence: 1, box: Rect(x: 0, y: 0, width: 1, height: 1))],
            revision: 3, languages: ["en"])
    }
}
