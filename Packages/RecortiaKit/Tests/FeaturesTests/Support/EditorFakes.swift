import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform
import RecortiaFixtures
import Testing

@testable import Features

// Fakes for the editor's services. Like Fakes.swift, none of them touches the screen, the
// pasteboard, the file system, or the network; suspending fakes hand control to the test.

/// Returns a configurable sanitized base; optionally suspends each render until the test resolves it.
@MainActor
final class EditorFakeRenderer: RenderService {
    /// Base image to return; nil makes renders a solid canvas-sized image.
    var baseImage: CGImage?
    var pending: Pending<Result<CGImage, TestError>>?
    /// When set, only base renders wait here, so a test can order base and output results.
    var basePending: Pending<Result<CGImage, TestError>>?
    var fails = false
    /// When set, both renders are drawn by this real renderer.
    var live: PrivacyRenderer?
    private(set) var baseRenders: [Document] = []
    private(set) var fullRenders: [Document] = []

    func render(_ document: Document, scale: Double) async throws -> CGImage {
        fullRenders.append(document)
        if let live, !fails { return try await live.render(document, scale: scale) }
        return try await produce(document)
    }

    func renderBase(_ document: Document, scale: Double) async throws -> CGImage {
        baseRenders.append(document)
        if let basePending { return try await basePending.wait().get() }
        if let live, !fails { return try await live.renderBase(document, scale: scale) }
        return try await produce(document)
    }

    private func produce(_ document: Document) async throws -> CGImage {
        if let pending { return try await pending.wait().get() }
        if fails { throw TestError() }
        if let baseImage { return baseImage }
        let width = max(1, Int(document.canvasSize.width.rounded()))
        let height = max(1, Int(document.canvasSize.height.rounded()))
        guard let image = makeImage(width: width, height: height) else { throw TestError() }
        return image
    }
}

@MainActor
final class EditorFakeTextRecognition: TextRecognitionService {
    var languages: [Locale.Language] = [
        Locale.Language(identifier: "en-US"), Locale.Language(identifier: "pt-BR"),
        Locale.Language(identifier: "fr-FR"),
    ]
    var lines: [OCRResult.Line] = []
    var pending: Pending<Void>?
    var languagesPending: Pending<Void>?
    var fails = false
    private(set) var recognizedSizes: [PixelSize] = []
    private(set) var requestedLanguages: [[Locale.Language]] = []

    func supportedLanguages() async -> [Locale.Language] {
        if let languagesPending { await languagesPending.wait() }
        return languages
    }

    func recognize(_ image: CGImage, languages: [Locale.Language]) async throws -> OCRResult {
        recognizedSizes.append(PixelSize(width: image.width, height: image.height))
        requestedLanguages.append(languages)
        if let pending { await pending.wait() }
        if fails { throw TestError() }
        return OCRResult(lines: lines, revision: 3, languages: languages.map(\.minimalIdentifier))
    }
}

@MainActor
final class EditorFakeQRDecoder: QRDecodingService {
    var payloads: [QRPayload] = []
    private(set) var decodeCount = 0

    func decode(_ image: CGImage) async throws -> [QRPayload] {
        decodeCount += 1
        return payloads
    }
}

/// Returns scripted regions and text lines; optionally suspends until the test resolves
/// `pending`. Records whether the caller had cancelled it by the time it would have returned.
@MainActor
final class FakeSensitiveText: SensitiveTextService {
    var regions: [PixelRect] = []
    var lines: [PixelRect] = []
    /// Finds the lines in an area without its hidden pixels, in place of `lines`.
    var reader: ((AssetID, PixelRect, [PixelRect]) async -> [PixelRect])?
    var pending: Pending<Void>?
    var error: (any Error)?
    private(set) var requests: [ImageAssetInfo] = []
    private(set) var lineRequests: [PixelRect] = []
    /// The hidden source pixels passed with each line request.
    private(set) var hiddenRequests: [[PixelRect]] = []
    private(set) var observedCancellation = false

    func sensitiveRegions(in asset: ImageAssetInfo) async throws -> [PixelRect] {
        requests.append(asset)
        return try await answer { self.regions }
    }

    func textLineRegions(
        in asset: ImageAssetInfo, within area: PixelRect, hiding hidden: [PixelRect]
    ) async throws -> [PixelRect] {
        lineRequests.append(area)
        hiddenRequests.append(hidden)
        return try await answer { await self.reader?(asset.id, area, hidden) ?? self.lines }
    }

    private func answer(_ result: () async -> [PixelRect]) async throws -> [PixelRect] {
        if let pending { await pending.wait() }
        if Task.isCancelled {
            observedCancellation = true
            throw CancellationError()
        }
        if let error { throw error }
        return await result()
    }
}

@MainActor
final class FakeTextClipboard: TextClipboardService {
    var fails = false
    private(set) var writes: [String] = []

    func writePlainText(_ text: String) -> Bool {
        guard !fails else { return false }
        writes.append(text)
        return true
    }
}

@MainActor
final class FakeLinkOpener: ExternalLinkOpenerService {
    private(set) var opened: [URL] = []

    func open(_ url: URL) -> Bool {
        opened.append(url)
        return true
    }
}

enum EditorFixtures {
    static func session(
        width: Int = 400, height: Int = 300, origin: AssetOrigin = .imported, undoLimit: Int = 200
    ) -> DocumentSession {
        let asset = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: width, height: height), origin: origin)
        return DocumentSession(document: Document(asset: asset), undoLimit: undoLimit)
    }

    static func captureGeometry(width: Int, height: Int, scale: Double) -> CaptureGeometry {
        CaptureGeometry(
            source: .region(displayID: 1),
            desktopBounds: Rect(x: 0, y: 0, width: Double(width) / scale, height: Double(height) / scale),
            pointPixelScale: scale, pixelSize: PixelSize(width: width, height: height),
            capturedAt: Date(timeIntervalSince1970: 0))
    }
}

/// An editor over fakes, plus pointer helpers that go through the viewport like the canvas does.
@MainActor
final class EditorHarness {
    let renderer = EditorFakeRenderer()
    let exporter = FakeExportService()
    let clipboard = FakeClipboard()
    let files = FakeFileSink()
    let drag = FakeDragSink()
    let printer = FakePrinter()
    let folders = FakeSaveFolders()
    let clock = ManualClock()
    let settings: SettingsStore
    let recognizer = EditorFakeTextRecognition()
    let qr = EditorFakeQRDecoder()
    let sensitiveText = FakeSensitiveText()
    let assets = FakeAssetService()
    let input = FakeImageInput()
    let textClipboard = FakeTextClipboard()
    let links = FakeLinkOpener()
    let export: ExportCoordinator
    let pins: PinsModel
    let model: EditorModel

    init(
        session: DocumentSession = EditorFixtures.session(), settings: SettingsStore? = nil,
        upload: (any GitHubUploadService)? = nil,
        configure: (EditorHarness) -> Void = { _ in }
    ) {
        self.settings = settings ?? SettingsStore(storage: MemoryPreferenceStorage())
        export = ExportCoordinator(
            exporter: exporter, clipboard: clipboard, files: files, drag: drag, printer: printer, folders: folders,
            clock: clock, settings: self.settings, upload: upload)
        pins = PinsModel(renderer: renderer, settings: self.settings, export: export)
        let environment = EditorEnvironment(
            renderer: renderer, export: export, folders: folders, textRecognition: recognizer, qrDecoder: qr,
            sensitiveText: sensitiveText, assets: assets, input: input, pins: pins, textClipboard: textClipboard,
            links: links, settings: self.settings, clock: clock)
        // Initialization queues the first render on the main actor; configure synchronously
        // before that task can call the fakes.
        model = EditorModel(session: session, environment: environment)
        configure(self)
    }

    /// A pointer gesture from `a` to `b` in document space: `max(1, steps)` drag updates, the last
    /// at `b`.
    func drag(
        _ a: (Double, Double), _ b: (Double, Double), steps: Int = 8, modifiers: EditorModifiers = []
    ) {
        let start = Point<DocumentSpace>(x: a.0, y: a.1), end = Point<DocumentSpace>(x: b.0, y: b.1)
        model.pointerDown(at: start, modifiers: modifiers)
        for i in 1...max(1, steps) {
            let t = Double(i) / Double(max(1, steps))
            model.pointerDragged(
                to: Point(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), modifiers: modifiers)
        }
        model.pointerUp(at: end, modifiers: modifiers)
    }

    /// The same gesture, starting from view points and converted through the viewport (EDIT-02).
    func dragInView(
        _ a: Point<ViewSpace>, _ b: Point<ViewSpace>, steps: Int = 8, modifiers: EditorModifiers = []
    ) {
        let viewport = model.viewport
        model.pointerDown(at: viewport.documentPoint(a), modifiers: modifiers)
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            model.pointerDragged(
                to: viewport.documentPoint(Point(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)),
                modifiers: modifiers)
        }
        model.pointerUp(at: viewport.documentPoint(b), modifiers: modifiers)
    }

    func click(_ x: Double, _ y: Double, modifiers: EditorModifiers = []) {
        model.pointerDown(at: Point(x: x, y: y), modifiers: modifiers)
        model.pointerUp(at: Point(x: x, y: y), modifiers: modifiers)
    }

    func settle() async {
        await model.settlePreviews()
        await drain()
    }
}

extension Document {
    /// Geometry and style only, without random IDs, for comparing documents built separately.
    var annotationShapes: [Annotation.Kind] { annotations.map(\.kind) }
}
