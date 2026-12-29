import CoreGraphics
import Domain
import Foundation
import ImageIO
import Imaging
import MacPlatform

@testable import Features

// Services for the tests that interrupt work at every point where it waits. Each async call stops at
// one `Gate` until the test answers it, also after the work was canceled: a real answer can arrive
// late. The compiler asks for every new service call here, and `WorkInventoryTests` checks that it
// goes through the gate.

/// Where every async service call waits for the test's answer.
@MainActor
final class Gate {
    enum Answer: Sendable {
        case success
        case failure
        /// Only for a sleep: it ends before its time has come.
        case early
    }

    struct Call {
        let id: Int
        /// The service function's name without its arguments.
        let name: String
        /// How long a sleep takes; nil for a service.
        let duration: Duration?
        fileprivate let pending: Pending<Answer>
    }

    private(set) var waiting: [Call] = []
    /// While open, every call but a sleep succeeds at once: for what the work under test needs before it starts.
    private(set) var isOpen = false
    private var lastID = 0
    /// How often each function was called since the gate closed.
    private(set) var names: [String: Int] = [:]
    /// The calls that got their answer in the same turn, once the gate closed.
    private(set) var immediate: [String] = []
    /// Which of them fails.
    var refusedImmediateCall: Int?

    func wait(_ function: String = #function, for duration: Duration? = nil) async -> Answer {
        guard !isOpen || duration != nil else {
            // A stream of frames would otherwise never let anybody else run.
            await Task.yield()
            return .success
        }
        lastID += 1
        let call = Call(
            id: lastID, name: String(function.prefix { $0 != "(" }), duration: duration, pending: Pending())
        names[call.name, default: 0] += 1
        waiting.append(call)
        return await call.pending.wait()
    }

    /// For a service call that answers in the same turn: false when it is the one that fails.
    func passes(_ function: String = #function) -> Bool {
        guard !isOpen else { return true }
        let name = String(function.prefix { $0 != "(" })
        names[name, default: 0] += 1
        immediate.append(name)
        return immediate.count - 1 != refusedImmediateCall
    }

    func answer(_ call: Call, with answer: Answer = .success) {
        guard let index = waiting.firstIndex(where: { $0.id == call.id }) else { return }
        waiting.remove(at: index).pending.resolve(answer)
    }

    func holds(_ names: Set<String>) -> Bool { waiting.contains { names.contains($0.name) } }

    func open() {
        isOpen = true
        for call in waiting where call.duration == nil { answer(call) }
    }

    func close() { isOpen = false }
}

/// What left the app or appeared on its own, in order.
@MainActor
final class Effects {
    private(set) var all: [String] = []
    func record(_ effect: String) { all.append(effect) }
}

/// Time passes only when the test answers a sleep. A canceled sleep can still end as if its time had come.
@MainActor
final class HeldClock: FeatureClock {
    private let gate: Gate
    private var elapsed: Duration = .zero

    init(_ gate: Gate) { self.gate = gate }

    func now() -> Date { Date(timeIntervalSince1970: 1_000_000) }
    func uptime() -> Duration { elapsed }

    func sleep(for duration: Duration) async throws {
        let deadline = elapsed + duration
        switch await gate.wait(for: duration) {
        case .success: elapsed = max(elapsed, deadline)
        case .early: break
        case .failure: throw CancellationError()
        }
    }

    /// Time passes, and nobody is woken.
    func pass(_ duration: Duration) { elapsed += duration }
}

@MainActor
final class HeldScroller: AutoScrollService {
    private let gate: Gate
    private let effects: Effects

    init(_ gate: Gate, _ effects: Effects) {
        self.gate = gate
        self.effects = effects
    }

    func step(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> AutoScrollStep {
        effects.record("page scrolled")
        return await gate.wait() == .success ? .scrolled : .targetLost
    }

    func isAtEnd(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> Bool? {
        await gate.wait() == .success ? true : nil
    }

    func stop() {}
}

@MainActor
final class HeldServices {
    static let display = DisplayInfo(
        id: 1, frame: Rect(x: 0, y: 0, width: 40, height: 30), pointPixelScale: 2, fingerprint: "1-40x30@2")

    let gate: Gate
    let effects: Effects
    var isGranted = true
    var isTrusted = true
    /// Such as time that passes: macOS answers in the same turn, and can take long.
    var whileAskingForDisplays: () -> Void = {}

    private var isStreaming = false
    private var isDragWithdrawn = false
    private(set) var acceptedFrameCount = 0
    private var stationaryFrames = 0
    private(set) var releasedImages = 0
    /// Pictures the app keeps that hold more pixels than they show, such as a part of a whole display.
    private(set) var oversizedImages: [String] = []

    init(gate: Gate, effects: Effects) {
        self.gate = gate
        self.effects = effects
    }

    private func image(_ size: PixelSize = PixelSize(width: 8, height: 8)) throws(ExportServiceError) -> CGImage {
        guard let image = makeImage(width: size.width, height: size.height) else {
            throw ExportServiceError(.renderFailed)
        }
        return image
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(file, image, nil)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }

    private func registered(_ image: CGImage, _ origin: AssetOrigin) -> ImageAssetInfo {
        // A row may be a little longer than its pixels; the part of a larger picture keeps the row of that one.
        if image.bytesPerRow > image.width * 4 + 64 {
            oversizedImages.append("\(image.width) pixels in a row of \(image.bytesPerRow) bytes")
        }
        return ImageAssetInfo(
            id: AssetID(), pixelSize: PixelSize(width: image.width, height: image.height), origin: origin)
    }

    private func snapshot(
        _ id: DocumentID, revision: UInt64, epoch: UInt64, _ options: ExportOptions, _ date: Date
    ) -> ShareSnapshot {
        ShareSnapshot(
            documentID: id, revision: revision, privacyEpoch: epoch, format: options.format,
            pixelSize: PixelSize(width: 8, height: 8), bytes: Data([0x89, 0x50]),
            filename: options.filenameTemplate.name(for: date, format: options.format, timeZone: .gmt))
    }
}

extension HeldServices: CaptureService, ScreenPermissionService, AccessibilityPermissionService,
    InterfaceElementFrameService, CaptureSoundService
{
    func displays() -> [DisplayInfo] {
        whileAskingForDisplays()
        return [Self.display]
    }

    func windows() async throws(CaptureError) -> [WindowInfo] {
        guard await gate.wait() == .success else { throw .system(code: -1) }
        return [
            WindowInfo(
                id: 42, ownerName: "Fixture", ownerPID: 1234, title: "Title",
                frame: Rect(x: 5, y: 5, width: 20, height: 20), displayID: 1)
        ]
    }

    func capture(
        _ target: CaptureTarget, showsCursor: Bool, includesShadow: Bool
    ) async throws(CaptureError) -> (CGImage, CaptureGeometry) {
        let scale = Self.display.pointPixelScale
        let (source, bounds): (CaptureSource, Rect<DesktopSpace>) =
            switch target {
            case .region(let rect, let display): (.region(displayID: display.id), rect)
            case .display(let display): (.display(id: display.id), display.frame)
            case .window(let window): (.window(id: window.id, displayID: window.displayID), window.frame)
            }
        let size = PixelSize(width: Int(bounds.width * scale), height: Int(bounds.height * scale))
        guard await gate.wait() == .success, let image = try? image(size) else { throw .system(code: -1) }
        return (
            image,
            CaptureGeometry(
                source: source, desktopBounds: bounds, pointPixelScale: scale, pixelSize: size,
                capturedAt: Date(timeIntervalSince1970: 0))
        )
    }

    func request() async -> Bool {
        isGranted = await gate.wait() == .success
        return isGranted
    }

    func requestWithPrompt() {}

    func frames(under windows: [WindowInfo]) async -> ElementSnapping.Walk? {
        guard await gate.wait() == .success else { return nil }
        return ElementSnapping.Walk(
            frames: [Rect(x: 6, y: 6, width: 10, height: 10)], visited: 1, stoppedBy: nil)
    }

    func playCaptureSound() {}
}

extension HeldServices: ImageAssetService, ImageInputService {
    func importImage(_ data: Data, origin: AssetOrigin) async throws(ImportError) -> ImageAssetInfo {
        guard await gate.wait() == .success else { throw .corrupt }
        return ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 16, height: 9), origin: origin)
    }

    func registerCapture(_ image: CGImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo {
        guard await gate.wait() == .success else { throw .corrupt }
        return registered(image, .captured(geometry))
    }

    func registerStitched(
        _ image: CGImage, partialReason: ScrollPartialReason?, pointPixelScale: Double
    ) async throws(ImportError) -> ImageAssetInfo {
        guard await gate.wait() == .success else { throw .corrupt }
        return registered(
            image, .scrollCapture(partialReason: partialReason, pointPixelScale: pointPixelScale))
    }

    func registerSanitized(_ image: CGImage) async throws(ImportError) -> ImageAssetInfo {
        guard await gate.wait() == .success else { throw .corrupt }
        return registered(image, .imported)
    }

    func release(_ id: AssetID) { releasedImages += 1 }

    func readFile(at url: URL) async throws(ImportError) -> Data {
        guard await gate.wait() == .success, let image = try? image(), let file = Self.png(image) else {
            throw .unreadable
        }
        return file
    }

    func readPasteboardImage() throws(ImportError) -> Data? { nil }
}

extension HeldServices: RenderService, ExportService {
    func render(_ document: Document, scale: Double) async throws -> CGImage {
        guard await gate.wait() == .success else { throw TestError() }
        return try image()
    }

    func renderBase(_ document: Document, scale: Double) async throws -> CGImage {
        guard await gate.wait() == .success else { throw TestError() }
        return try image(
            PixelSize(width: Int(document.canvasSize.width), height: Int(document.canvasSize.height)))
    }

    func makeSnapshot(
        of session: DocumentSession, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> ShareSnapshot {
        guard await gate.wait() == .success else { throw ExportServiceError(.renderFailed) }
        return snapshot(
            session.document.id, revision: session.revision, epoch: session.privacyEpoch, options, date)
    }

    func makeSnapshot(
        ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> ShareSnapshot {
        guard await gate.wait() == .success else { throw ExportServiceError(.renderFailed) }
        return snapshot(exportID, revision: 0, epoch: privacyEpoch, options, date)
    }

    func makeCarouselSnapshots(
        of session: DocumentSession, sliceCount: Int, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> [ShareSnapshot] {
        guard await gate.wait() == .success else { throw ExportServiceError(.renderFailed) }
        return (0..<sliceCount).map { _ in
            snapshot(session.document.id, revision: session.revision, epoch: session.privacyEpoch, options, date)
        }
    }
}

extension HeldServices: ClipboardSinkService, PrintSinkService, FileSinkService, DragSinkService,
    GitHubUploadService, SaveFolderService, TextClipboardService, ExternalLinkOpenerService
{
    func write(_ snapshot: ShareSnapshot) throws(SinkError) {
        guard gate.passes() else { throw .clipboardWriteFailed }
        effects.record("copied")
    }

    func present(_ snapshot: ShareSnapshot) throws(SinkError) {
        guard gate.passes() else { throw .printFailed }
        effects.record("print panel shown")
    }

    // A save is decided when it is called: from then on the file is on its way to the disk.
    func save(_ snapshot: ShareSnapshot, to url: URL, overwrite: Bool) async throws(SinkError) -> URL {
        effects.record("file written")
        guard await gate.wait() == .success else { throw .diskFull }
        return url
    }

    func saveUnique(_ snapshot: ShareSnapshot, in folder: URL) async throws(SinkError) -> URL {
        effects.record("file written")
        guard await gate.wait() == .success else { throw .diskFull }
        return folder.appending(path: snapshot.suggestedFilename)
    }

    func deliver(_ snapshot: ShareSnapshot, lease: ExportLease) async throws(SinkError) -> DragDeliveryOutcome {
        isDragWithdrawn = false
        let answer = await gate.wait()
        guard !isDragWithdrawn else { return .canceledByUser }
        guard answer == .success else { throw .diskFull }
        return lease.whileValid { effects.record("dragged out") } == nil ? .canceledByUser : .delivered
    }

    func dismiss() {
        isDragWithdrawn = true
        for call in gate.waiting where call.name == "deliver" { gate.answer(call) }
    }

    func reportLeftover(_ name: String) {}

    func upload(
        _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
        isLive: @escaping @MainActor @Sendable () -> Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws(GitHubUploadFailure) -> URL {
        guard isLive() else { throw .staleDocument }
        guard await gate.wait() == .success else { throw .network }
        guard isCurrent(), let link = URL(string: "https://example.com/capture.png") else {
            throw .staleDocument
        }
        effects.record("uploaded")
        guard await gate.wait("uploadAnswer") == .success else { throw .completionUnknown }
        return link
    }

    func resolveFolder(bookmark: Data) -> URL? {
        gate.passes() ? URL(filePath: "/tmp/recortia-tests", directoryHint: .isDirectory) : nil
    }

    func writePlainText(_ text: String) -> Bool {
        guard gate.passes() else { return false }
        effects.record("text copied")
        return true
    }

    func open(_ url: URL) -> Bool {
        guard gate.passes() else { return false }
        effects.record("link opened")
        return true
    }
}

extension HeldServices: TextRecognitionService, QRDecodingService, SensitiveTextService {
    func supportedLanguages() async -> [Locale.Language] {
        guard await gate.wait() == .success else { return [] }
        return [Locale.Language(identifier: "en-US"), Locale.Language(identifier: "pt-BR")]
    }

    func recognize(_ image: CGImage, languages: [Locale.Language]) async throws -> OCRResult {
        guard await gate.wait() == .success else { throw TestError() }
        let line = OCRResult.Line(text: "Text", confidence: 1, box: Rect(x: 1, y: 1, width: 4, height: 2))
        return OCRResult(lines: [line], revision: 3, languages: languages.map(\.minimalIdentifier))
    }

    func decode(_ image: CGImage) async throws -> [QRPayload] {
        guard await gate.wait() == .success else { throw TestError() }
        return [QRPayload(bytes: Data("code".utf8), string: "code", kind: .text)]
    }

    func sensitiveRegions(in asset: ImageAssetInfo) async throws -> [PixelRect] {
        guard await gate.wait() == .success else { throw TestError() }
        return [PixelRect(x: 2, y: 2, width: 10, height: 6)]
    }

    func textLineRegions(
        in asset: ImageAssetInfo, within area: PixelRect, hiding hidden: [PixelRect]
    ) async throws -> [PixelRect] {
        guard await gate.wait() == .success else { throw TestError() }
        return [PixelRect(x: area.x + 1, y: area.y + 1, width: area.width - 2, height: 4)]
    }
}

/// The page moves for two frames and then stays: automatic scrolling reaches its end.
extension HeldServices: ScrollFrameSourceService, ScrollStitchService {
    func start(_ target: CaptureTarget) async throws(CaptureError) {
        isStreaming = true
        guard await gate.wait() == .success else { throw .targetUnavailable }
    }

    func nextFrame() async throws(CaptureError) -> CGImage {
        let answer = await gate.wait()
        guard isStreaming else { throw .canceled }
        guard answer == .success, let image = try? image() else { throw .targetUnavailable }
        return image
    }

    func stop() {
        isStreaming = false
        for call in gate.waiting where call.name == "nextFrame" { gate.answer(call) }
    }

    func reset(direction: ScrollCaptureDirection) {
        acceptedFrameCount = 0
        stationaryFrames = 0
    }

    func append(_ frame: CGImage, elapsed: Duration) async -> ScrollAppendResult {
        guard await gate.wait() == .success else { return .ambiguous(.ambiguousMatch) }
        guard acceptedFrameCount < 2 else {
            stationaryFrames += 1
            return .stationary
        }
        acceptedFrameCount += 1
        return .accepted(offset: 4)
    }

    var outputSize: PixelSize { PixelSize(width: 8, height: 4 + 4 * acceptedFrameCount) }
    var fixedEndLength: Int { 0 }
    var endOfPageDetected: Bool { stationaryFrames >= ScrollStitcher.endOfPageStationaryFrames }

    func preview(maxLength: Int) async -> CGImage? {
        await gate.wait() == .success ? try? image() : nil
    }

    func assemble() async throws -> CGImage {
        guard await gate.wait() == .success else { throw ExportServiceError(.budgetExceeded) }
        return try image(outputSize)
    }
}
