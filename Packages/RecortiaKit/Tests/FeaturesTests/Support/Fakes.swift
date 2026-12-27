import CoreGraphics
import CryptoKit
import Domain
import Foundation
import Imaging
import MacPlatform
import Testing

@testable import Features

// In-memory fakes for every Features service. They never touch the screen, the pasteboard,
// TCC, or the file system. Suspending fakes hand control to the test through `Pending`, so a
// test decides exactly when (and whether) a completion arrives: before or after a cancel.

// MARK: - Helpers

/// Answers the test gave that have not reached whoever waits for them. They go through another
/// thread, so on a busy Mac any number of main-actor turns can pass before they arrive.
@MainActor private var answersOnTheirWay = 0

/// A value the test resolves later; each `wait()` suspends until `resolve` is called.
@MainActor
final class Pending<Value: Sendable> {
    private var waiters: [CheckedContinuation<Value, Never>] = []

    var waiterCount: Int { waiters.count }

    func wait() async -> Value {
        defer { answersOnTheirWay -= 1 }
        return await withCheckedContinuation { waiters.append($0) }
    }

    /// Resumes one waiter, the oldest unless told otherwise; returns false when nobody is waiting.
    @discardableResult
    func resolve(_ value: Value, at index: Int = 0) -> Bool {
        guard waiters.indices.contains(index) else { return false }
        answersOnTheirWay += 1
        waiters.remove(at: index).resume(returning: value)
        return true
    }
}

@MainActor
func waitFor(
    _ description: String, limit: Int = 500, sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @MainActor () -> Bool
) async {
    for _ in 0..<limit {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("Timed out waiting for: \(description)", sourceLocation: sourceLocation)
}

/// Lets queued main-actor work run, and what the test answered arrive, without asserting anything.
@MainActor
func drain(_ turns: Int = 100) async {
    var hasArrived = false
    while !hasArrived {
        hasArrived = answersOnTheirWay == 0
        for _ in 0..<turns { await Task.yield() }
    }
}

/// Lets an export the test started go on until `isAtRest`: it waits for the test, or it is over. Its render
/// comes back through another thread, and no fake sees that, so `drain` alone can be too short on a busy
/// Mac. Throws when the export is stuck, so that a long run ends there.
@MainActor
func settle(_ isAtRest: @MainActor () -> Bool) async throws {
    await waitFor("the export to need the test or be over", limit: 1_000_000, isAtRest)
    try #require(isAtRest())
    await drain(16)
}

func makeImage(width: Int = 8, height: Int = 8) -> CGImage? {
    guard
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
}

enum TestFixtures {
    static let primaryDisplay = DisplayInfo(
        id: 1, frame: Rect(x: 0, y: 0, width: 1512, height: 982), pointPixelScale: 2, fingerprint: "1-1512x982@2")
    /// A 1x display placed to the left of and above the primary (negative desktop origin).
    static let leftDisplay = DisplayInfo(
        id: 2, frame: Rect(x: -1920, y: -200, width: 1920, height: 1080), pointPixelScale: 1,
        fingerprint: "2-1920x1080@1")
    static let window = WindowInfo(
        id: 42, ownerName: "Fixture", ownerPID: 1234, title: "Secret title",
        frame: Rect(x: 10, y: 10, width: 300, height: 200),
        displayID: 1)

    static func geometry(for target: CaptureTarget) -> CaptureGeometry {
        switch target {
        case .region(let rect, let display):
            CaptureGeometry(
                source: .region(displayID: display.id), desktopBounds: rect, pointPixelScale: display.pointPixelScale,
                pixelSize: PixelSize(
                    width: Int(rect.width * display.pointPixelScale), height: Int(rect.height * display.pointPixelScale)
                ),
                capturedAt: Date(timeIntervalSince1970: 0))
        case .display(let display):
            CaptureGeometry(
                source: .display(id: display.id), desktopBounds: display.frame,
                pointPixelScale: display.pointPixelScale,
                pixelSize: PixelSize(width: 10, height: 10), capturedAt: Date(timeIntervalSince1970: 0))
        case .window(let window):
            CaptureGeometry(
                source: .window(id: window.id, displayID: window.displayID), desktopBounds: window.frame,
                pointPixelScale: 2,
                pixelSize: PixelSize(width: 10, height: 10), capturedAt: Date(timeIntervalSince1970: 0))
        }
    }

    static func session(width: Int = 8, height: Int = 8) -> DocumentSession {
        let asset = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: width, height: height), origin: .imported)
        return DocumentSession(document: Document(asset: asset))
    }
}

// MARK: - Clock

@MainActor
final class ManualClock: FeatureClock {
    private struct Sleeper {
        let id: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private(set) var current = Date(timeIntervalSince1970: 1_000_000)
    private var sleepers: [Sleeper] = []
    private(set) var sleepRequests: [Duration] = []

    var pendingSleepCount: Int { sleepers.count }

    func now() -> Date { current }

    func sleep(for duration: Duration) async throws {
        sleepRequests.append(duration)
        let id = UUID()
        let deadline = elapsed + duration
        defer { answersOnTheirWay -= 1 }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    answersOnTheirWay += 1
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelSleeper(id) }
        }
    }

    /// A wall-clock correction: the date moves, elapsed time and pending sleeps do not.
    func jumpWallClock(bySeconds seconds: Double) {
        current = current.addingTimeInterval(seconds)
    }

    private var elapsed: Duration = .zero
    func uptime() -> Duration { elapsed }

    func advance(bySeconds seconds: Double) {
        current = current.addingTimeInterval(seconds)
        elapsed += .seconds(seconds)
        let due = sleepers.filter { $0.deadline <= elapsed }
        sleepers.removeAll { $0.deadline <= elapsed }
        answersOnTheirWay += due.count
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Time passes but no sleeper wakes: a timer that started late or whose continuation is still
    /// queued. A later `advance` wakes whatever is due by then.
    func stall(bySeconds seconds: Double) {
        current = current.addingTimeInterval(seconds)
        elapsed += .seconds(seconds)
    }

    private func cancelSleeper(_ id: UUID) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        answersOnTheirWay += 1
        sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// A clock whose sleepers wake only when told, early or late. One whose task was canceled can still
/// wake as if its time had come: a real sleep can end just before the cancel.
@MainActor
final class HandClock: FeatureClock {
    private struct Sleeper {
        let id: Int
        let duration: Duration
        let continuation: CheckedContinuation<Void, Never>
        var isCanceled = false
    }

    private var sleepers: [Sleeper] = []
    private var elapsed: Duration = .zero
    private var lastID = 0

    var hasTimer: Bool { sleepers.contains { !$0.isCanceled } }
    var hasCanceledTimer: Bool { sleepers.contains(where: \.isCanceled) }

    func now() -> Date { Date(timeIntervalSince1970: 0) }
    func uptime() -> Duration { elapsed }

    /// Time passes and nobody wakes yet.
    func pass(_ duration: Duration) { elapsed += duration }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        lastID += 1
        let id = lastID
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                sleepers.append(Sleeper(id: id, duration: duration, continuation: $0))
            }
        } onCancel: {
            Task { @MainActor in self.markCanceled(id) }
        }
        answersOnTheirWay -= 1
    }

    private func markCanceled(_ id: Int) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers[index].isCanceled = true
    }

    /// Wakes the timers that still count, or the canceled ones.
    func wake(canceled: Bool = false, where isChosen: (Duration) -> Bool = { _ in true }) {
        let woken = sleepers.filter { $0.isCanceled == canceled && isChosen($0.duration) }
        sleepers.removeAll { sleeper in woken.contains { $0.id == sleeper.id } }
        answersOnTheirWay += woken.count
        woken.forEach { $0.continuation.resume() }
    }
}

// MARK: - Capture and permissions

@MainActor
final class FakeCaptureService: CaptureService {
    var displayList: [DisplayInfo] = [TestFixtures.primaryDisplay]
    var windowResult: Result<[WindowInfo], CaptureError> = .success([TestFixtures.window])
    /// When set, `capture` suspends until the test resolves it; otherwise it succeeds immediately.
    var pendingCapture: Pending<Result<(CGImage, CaptureGeometry), CaptureError>>?
    var immediateCaptureError: CaptureError?

    private(set) var captureCalls: [CaptureTarget] = []
    private(set) var lastOptions: (showsCursor: Bool, includesShadow: Bool)?
    private(set) var activeCaptures = 0
    private(set) var maxConcurrentCaptures = 0
    private(set) var windowCalls = 0

    /// Runs before the displays are listed: a slow system, or a display that just changed.
    var onDisplays: () -> Void = {}

    func displays() -> [DisplayInfo] {
        onDisplays()
        return displayList
    }

    func windows() async throws(CaptureError) -> [WindowInfo] {
        windowCalls += 1
        return try windowResult.get()
    }

    func capture(_ target: CaptureTarget, showsCursor: Bool, includesShadow: Bool) async throws(CaptureError)
        -> (CGImage, CaptureGeometry)
    {
        captureCalls.append(target)
        lastOptions = (showsCursor, includesShadow)
        activeCaptures += 1
        maxConcurrentCaptures = max(maxConcurrentCaptures, activeCaptures)
        defer { activeCaptures -= 1 }
        if let pendingCapture {
            return try await pendingCapture.wait().get()
        }
        if let immediateCaptureError { throw immediateCaptureError }
        guard let image = makeImage() else { throw .system(code: -99) }
        return (image, TestFixtures.geometry(for: target))
    }
}

/// Element frames for region snapping (B-7). It has no prompt path to count: the service protocol
/// offers none. `pending` holds each read until the test resolves it, oldest first.
@MainActor
final class FakeInterfaceElements: InterfaceElementFrameService {
    var result: ElementSnapping.Walk?
    var pending: Pending<ElementSnapping.Walk?>?
    private(set) var calls: [[WindowInfo]] = []

    func frames(under windows: [WindowInfo]) async -> ElementSnapping.Walk? {
        calls.append(windows)
        if let pending { return await pending.wait() }
        return result
    }
}

@MainActor
final class FakeCaptureSound: CaptureSoundService {
    private(set) var playCount = 0
    func playCaptureSound() { playCount += 1 }
}

@MainActor
final class FakeScreenPermission: ScreenPermissionService {
    var isGranted: Bool
    /// When set, `request` suspends until resolved; otherwise it answers `grantOnRequest`.
    var pendingRequest: Pending<Bool>?
    var grantOnRequest = false
    private(set) var requestCount = 0

    init(isGranted: Bool = true) {
        self.isGranted = isGranted
    }

    func request() async -> Bool {
        requestCount += 1
        let granted: Bool
        if let pendingRequest {
            granted = await pendingRequest.wait()
        } else {
            granted = grantOnRequest
        }
        if granted { isGranted = true }
        return granted
    }
}

@MainActor
final class FakeAccessibilityPermission: AccessibilityPermissionService {
    var isTrusted: Bool
    private(set) var promptCount = 0

    init(isTrusted: Bool = false) {
        self.isTrusted = isTrusted
    }

    func requestWithPrompt() { promptCount += 1 }
}

// MARK: - Assets and input

@MainActor
final class FakeAssetService: ImageAssetService {
    var importError: ImportError?
    var pendingImport: Pending<Void>?
    private(set) var imported: [(byteCount: Int, origin: AssetOrigin)] = []
    private(set) var registeredCaptures: [ImageAssetInfo] = []
    private(set) var registeredStitched: [ImageAssetInfo] = []
    private(set) var released: [AssetID] = []
    var pendingCanonicalRegistration: Pending<Void>?
    /// When set, imports decode for real into this store, so exports can render them.
    var store: ImageStore?
    /// Without a store, report the size the file declares instead of 16 × 9, without decoding.
    var reportsDeclaredSize = false

    func importImage(_ data: Data, origin: AssetOrigin) async throws(ImportError) -> ImageAssetInfo {
        if let pendingImport { await pendingImport.wait() }
        if let importError { throw importError }
        imported.append((data.count, origin))
        if let store { return await store.insert(try ImageDecoder.decode(data), origin: origin) }
        let size = reportsDeclaredSize ? try ImageHeader.pixelSize(data) : PixelSize(width: 16, height: 9)
        return ImageAssetInfo(id: AssetID(), pixelSize: size, origin: origin)
    }

    func registerCapture(_ image: CGImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo {
        if store != nil {
            return await registerCapture(try ImageDecoder.canonicalize(image), geometry: geometry)
        }
        return recordCapture(
            ImageAssetInfo(
                id: AssetID(), pixelSize: PixelSize(width: image.width, height: image.height),
                origin: .captured(geometry)))
    }

    func registerCapture(_ image: DecodedImage, geometry: CaptureGeometry) async -> ImageAssetInfo {
        if let pendingCanonicalRegistration { await pendingCanonicalRegistration.wait() }
        let origin = AssetOrigin.captured(geometry)
        if let store { return recordCapture(await store.insert(image, origin: origin)) }
        return recordCapture(ImageAssetInfo(id: AssetID(), pixelSize: image.pixelSize, origin: origin))
    }

    private func recordCapture(_ info: ImageAssetInfo) -> ImageAssetInfo {
        registeredCaptures.append(info)
        return info
    }

    func registerStitched(_ image: CGImage, partialReason: ScrollPartialReason?, pointPixelScale: Double)
        async throws(ImportError) -> ImageAssetInfo
    {
        let origin = AssetOrigin.scrollCapture(partialReason: partialReason, pointPixelScale: pointPixelScale)
        let info: ImageAssetInfo
        if let store {
            info = await store.insert(try ImageDecoder.canonicalize(image), origin: origin)
        } else {
            info = ImageAssetInfo(
                id: AssetID(), pixelSize: PixelSize(width: image.width, height: image.height), origin: origin)
        }
        registeredStitched.append(info)
        return info
    }

    func release(_ id: AssetID) {
        released.append(id)
        if let store { Task { await store.remove(id) } }
    }
}

@MainActor
final class FakeImageInput: ImageInputService {
    var pendingRead: Pending<Void>?
    var files: [URL: Result<Data, ImportError>] = [:]
    var pasteboardData: Data?
    private(set) var pasteboardReads = 0
    private(set) var fileReads: [URL] = []

    func readFile(at url: URL) async throws(ImportError) -> Data {
        fileReads.append(url)
        if let pendingRead { await pendingRead.wait() }
        guard let result = files[url] else { throw .unreadable }
        return try result.get()
    }

    func readPasteboardImage() throws(ImportError) -> Data? {
        pasteboardReads += 1
        return pasteboardData
    }
}

// MARK: - Render and export

@MainActor
final class FakeRenderService: RenderService {
    var pending: Pending<Result<CGImage, ExportServiceError>>?
    var shouldFail = false
    private(set) var renderCount = 0

    func render(_ document: Document, scale: Double) async throws -> CGImage {
        renderCount += 1
        if let pending { return try await pending.wait().get() }
        if shouldFail { throw ExportServiceError(.renderFailed) }
        guard let image = makeImage() else { throw ExportServiceError(.renderFailed) }
        return image
    }

    func renderBase(_ document: Document, scale: Double) async throws -> CGImage {
        try await render(document, scale: scale)
    }
}

@MainActor
final class FakeExportService: ExportService {
    var pending: Pending<Result<Void, ExportServiceError>>?
    var failure: ExportFailure?
    /// When set, document snapshots come from this real pipeline, so their bytes are the export's.
    var pipeline: ExportPipeline?
    private(set) var snapshotCount = 0
    private(set) var snapshotCancellationCount = 0
    private(set) var lastOptions: ExportOptions?

    func makeSnapshot(of session: DocumentSession, options: ExportOptions, date: Date) async throws(ExportServiceError)
        -> ShareSnapshot
    {
        snapshotCount += 1
        lastOptions = options
        if let pending { try await pending.wait().get() }
        if Task.isCancelled { snapshotCancellationCount += 1 }
        if let failure { throw ExportServiceError(failure) }
        if let pipeline {
            do { return try await pipeline.snapshot(of: session, options: options, date: date) } catch {
                throw ExportServiceError(.renderFailed)
            }
        }
        return ShareSnapshot(
            documentID: session.document.id, revision: session.revision, privacyEpoch: session.privacyEpoch,
            format: options.format, pixelSize: PixelSize(width: 8, height: 8), bytes: Data([0x89, 0x50]),
            filename: options.filenameTemplate.name(for: date, format: options.format, timeZone: .gmt))
    }

    private(set) var pinnedRequests: [(image: CGImage, exportID: DocumentID, options: ExportOptions)] = []

    func makeSnapshot(
        ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> ShareSnapshot {
        pinnedRequests.append((image, exportID, options))
        if let pending { try await pending.wait().get() }
        if Task.isCancelled { snapshotCancellationCount += 1 }
        if let failure { throw ExportServiceError(failure) }
        return ShareSnapshot(
            documentID: exportID, revision: 0, privacyEpoch: privacyEpoch, format: options.format,
            pixelSize: PixelSize(width: image.width, height: image.height), bytes: Data([0x89, 0x50]),
            filename: options.filenameTemplate.name(for: date, format: options.format, timeZone: .gmt))
    }
}

@MainActor
final class FakeClipboard: ClipboardSinkService {
    var error: SinkError?
    private(set) var writes: [ShareSnapshot] = []

    func write(_ snapshot: ShareSnapshot) throws(SinkError) {
        if let error { throw error }
        writes.append(snapshot)
    }
}

/// Records what reaches the print panel; never shows one.
@MainActor
final class FakePrinter: PrintSinkService {
    var error: SinkError?
    private(set) var presented: [ShareSnapshot] = []

    func present(_ snapshot: ShareSnapshot) throws(SinkError) {
        if let error { throw error }
        presented.append(snapshot)
    }
}

@MainActor
final class FakeFileSink: FileSinkService {
    var error: SinkError?
    /// Files that exist: exclusive creation of one of them fails as the real sink does.
    var existing: Set<URL> = []
    var pending: Pending<Void>?
    private(set) var saves: [(snapshot: ShareSnapshot, url: URL, overwrite: Bool)] = []
    private(set) var uniqueSaves: [(snapshot: ShareSnapshot, folder: URL)] = []

    func save(_ snapshot: ShareSnapshot, to url: URL, overwrite: Bool) async throws(SinkError) -> URL {
        if let pending { await pending.wait() }
        if let error { throw error }
        if !overwrite, existing.contains(url) { throw .destinationExists }
        existing.insert(url)
        saves.append((snapshot, url, overwrite))
        return url
    }

    func saveUnique(_ snapshot: ShareSnapshot, in folder: URL) async throws(SinkError) -> URL {
        if let pending { await pending.wait() }
        if let error { throw error }
        uniqueSaves.append((snapshot, folder))
        return folder.appendingPathComponent(snapshot.suggestedFilename)
    }
}

@MainActor
final class FakeDragSink: DragSinkService {
    var outcome: Result<DragDeliveryOutcome, SinkError> = .success(.delivered)
    /// When set, `deliver` waits here, like the live chip waiting for the user to drag.
    var pending: Pending<DragDeliveryOutcome>?
    private(set) var deliveries: [ShareSnapshot] = []
    private(set) var leases: [ExportLease] = []
    private(set) var dismissCount = 0
    /// Bytes a receiver actually got: the live file promise writes only while the lease holds.
    private(set) var writtenSnapshots: [ShareSnapshot] = []
    /// False models a receiver that accepted the drop but has not asked for the file yet.
    var commitOnDelivery = true

    func deliver(_ snapshot: ShareSnapshot, lease: ExportLease) async throws(SinkError) -> DragDeliveryOutcome {
        deliveries.append(snapshot)
        leases.append(lease)
        let result: DragDeliveryOutcome
        if let pending {
            result = await pending.wait()
        } else {
            result = try outcome.get()
        }
        // The live file promise writes under the lease, which commits it.
        if result == .delivered, commitOnDelivery { _ = lease.whileValid { writtenSnapshots.append(snapshot) } }
        return result
    }

    func dismiss() {
        dismissCount += 1
        pending?.resolve(.canceledByUser)
    }

    func reportLeftover(_ name: String) {}
}

@MainActor
final class FakeSaveFolders: SaveFolderService {
    var folder: URL?
    func resolveFolder(bookmark: Data) -> URL? { folder }
}

// MARK: - OCR

@MainActor
final class FakeTextRecognition: TextRecognitionService {
    var languages: [Locale.Language] = [Locale.Language(identifier: "en-US"), Locale.Language(identifier: "pt-BR")]

    func supportedLanguages() async -> [Locale.Language] { languages }

    func recognize(_ image: CGImage, languages: [Locale.Language]) async throws -> OCRResult {
        OCRResult(lines: [], revision: 3, languages: languages.map(\.minimalIdentifier))
    }
}

// MARK: - Scrolling

@MainActor
final class FakeFrameSource: ScrollFrameSourceService {
    var startError: CaptureError?
    let frames = Pending<Result<CGImage, CaptureError>>()
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var stopped = false

    /// When set, each `start` suspends until `starts.resolve(())`, like a stream that takes time to open.
    var holdStarts = false
    let starts = Pending<Void>()

    func start(_ target: CaptureTarget) async throws(CaptureError) {
        startCount += 1
        stopped = false
        if holdStarts { await starts.wait() }
        if let startError { throw startError }
    }

    func nextFrame() async throws(CaptureError) -> CGImage {
        let result = await frames.wait()
        return try result.get()
    }

    func stop() {
        stopCount += 1
        stopped = true
        // A real stream resumes any waiter with `.canceled`; resolve all outstanding waits.
        while frames.resolve(.failure(.canceled)) {}
    }

    /// Delivers one frame to the model's pending `nextFrame()` call.
    @discardableResult
    func deliver(width: Int = 8, height: Int = 8) -> Bool {
        guard let image = makeImage(width: width, height: height) else { return false }
        return frames.resolve(.success(image))
    }
}

@MainActor
final class FakeStitcher: ScrollStitchService {
    /// Results handed out in order for each `append`; `.accepted(offset: 0)` when exhausted.
    var script: [ScrollAppendResult] = []
    var frameHeight = 100
    var assembleFails = false
    private(set) var appendCount = 0
    private(set) var lastElapsed: Duration?
    private(set) var resetCount = 0
    /// The direction of the latest `reset`; a horizontal stitch grows in width.
    private(set) var direction = ScrollCaptureDirection.vertical
    private(set) var acceptedFrameCount = 0
    private(set) var outputSize = PixelSize(width: 0, height: 0)
    var fixedEndLength = 0
    /// Mirrors `ScrollStitcher`'s stationarity threshold; the model still needs the target's
    /// confirmation to call an automatic capture complete.
    var stationaryFramesForEnd = ScrollStitcher.endOfPageStationaryFrames
    private(set) var consecutiveStationary = 0

    var endOfPageDetected: Bool { acceptedFrameCount > 0 && consecutiveStationary >= stationaryFramesForEnd }

    func reset(direction: ScrollCaptureDirection) {
        resetCount += 1
        self.direction = direction
        acceptedFrameCount = 0
        consecutiveStationary = 0
        outputSize = PixelSize(width: 0, height: 0)
    }

    /// When set, each `append` suspends until `appends.resolve(())`, like a slow stitch.
    var holdAppends = false
    let appends = Pending<Void>()

    func append(_ frame: CGImage, elapsed: Duration) async -> ScrollAppendResult {
        let resets = resetCount
        if holdAppends { await appends.wait() }
        appendCount += 1
        lastElapsed = elapsed
        let result = script.isEmpty ? .accepted(offset: 40) : script.removeFirst()
        // Like the live stitcher: after a reset the counters belong to a newer stitch.
        guard resets == resetCount else { return result }
        switch result {
        case .accepted(let offset):
            acceptedFrameCount += 1
            consecutiveStationary = 0
            if direction == .horizontal {
                let added = outputSize.width == 0 ? frame.width : offset
                outputSize = PixelSize(width: outputSize.width + added, height: frame.height)
            } else {
                let added = outputSize.height == 0 ? frameHeight : offset
                outputSize = PixelSize(width: frame.width, height: outputSize.height + added)
            }
        case .stationary:
            consecutiveStationary += 1
        case .ambiguous:
            consecutiveStationary = 0
        case .limitReached:
            break
        }
        return result
    }

    var previewFails = false
    /// When set, `preview` suspends until `previews.resolve(())`, like a slow downscale.
    var holdPreview = false
    let previews = Pending<Void>()
    func preview(maxLength: Int) async -> CGImage? {
        if holdPreview { await previews.wait() }
        return acceptedFrameCount > 0 && !previewFails ? makeImage(width: 4, height: 8) : nil
    }

    /// When set, the first `assemble` suspends until `assembles.resolve(())`, like a large stitch.
    /// Later calls never wait, so an assembly a missing guard admits shows in `assembleCount`
    /// instead of hanging the test.
    var holdFirstAssemble = false
    /// When set, every `assemble` suspends.
    var holdAssembles = false
    let assembles = Pending<Void>()
    private(set) var assembleCount = 0
    /// When set, `assemble` returns this image instead of a blank one of the stitched size.
    var assembled: CGImage?

    func assemble() async throws -> CGImage {
        assembleCount += 1
        if holdAssembles || (holdFirstAssemble && assembleCount == 1) { await assembles.wait() }
        if assembleFails { throw ExportServiceError(.budgetExceeded) }
        if let assembled { return assembled }
        guard let image = makeImage(width: max(1, outputSize.width), height: max(1, outputSize.height)) else {
            throw ExportServiceError(.renderFailed)
        }
        return image
    }
}

@MainActor
final class FakeAutoScroller: AutoScrollService {
    var steps: [AutoScrollStep] = []
    var holdSteps = false
    let pendingSteps = Pending<Void>()
    private(set) var stepCount = 0
    private(set) var stopCount = 0
    /// The direction of every step and end-of-page question, in order.
    private(set) var stepDirections: [ScrollCaptureDirection] = []
    private(set) var endQueryDirections: [ScrollCaptureDirection] = []

    func step(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> AutoScrollStep {
        stepCount += 1
        stepDirections.append(direction)
        if holdSteps { await pendingSteps.wait() }
        return steps.isEmpty ? .scrolled : steps.removeFirst()
    }

    func stop() { stopCount += 1 }

    /// What the target reports about its scroll position; nil when it cannot tell.
    var atEnd: Bool?
    var holdEndQueries = false
    let pendingEndQueries = Pending<Void>()
    func isAtEnd(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> Bool? {
        endQueryDirections.append(direction)
        if holdEndQueries { await pendingEndQueries.wait() }
        return atEnd
    }
}

// MARK: - System

@MainActor
final class FakeLoginItem: LoginItemService {
    var isEnabled = false
    var error: (any Error)?

    func setEnabled(_ enabled: Bool) throws {
        if let error { throw error }
        isEnabled = enabled
    }
}

@MainActor
/// HMAC-SHA256 under a fixed test key, so stores reloaded in one test verify each other's seals.
final class FixedKeyPreferenceIntegrity: PreferenceIntegrityService {
    private let key: SymmetricKey
    private let available: Bool

    init(key: Data = Data(repeating: 7, count: 32), available: Bool = true) {
        self.key = SymmetricKey(data: key)
        self.available = available
    }

    func seal(_ data: Data) -> Data? {
        guard available else { return nil }
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }

    func verify(_ data: Data, seal: Data) -> Bool {
        available && HMAC<SHA256>.isValidAuthenticationCode(seal, authenticating: data, using: key)
    }
}

extension SettingsStore {
    convenience init(storage: any PreferenceStorage, encodesHEIC: Bool = true) {
        self.init(storage: storage, integrity: FixedKeyPreferenceIntegrity(), encodesHEIC: encodesHEIC)
    }
}

final class MemoryPreferenceStorage: PreferenceStorage {
    var values: [String: Data] = [:]
    private(set) var writeCount = 0

    func preferenceData(forKey key: String) -> Data? { values[key] }

    func setPreferenceData(_ data: Data?, forKey key: String) {
        writeCount += 1
        values[key] = data
    }
}

@MainActor
final class FakeShortcutRegistry: ShortcutRegistry {
    var assigned: Set<String>
    /// Commands that use another command's keys. Every other assigned command has its own.
    var sharing: [String: String] = [:]
    var failing: Set<String> = []
    var takenBySystem: Set<String> = []
    private(set) var registered: [String: Bool] = [:]
    private(set) var probed: [String] = []

    init(assigned: Set<String>) { self.assigned = assigned }

    func keys(ofShortcutNamed name: String) -> AnyHashable? { assigned.contains(name) ? sharing[name] ?? name : nil }
    func isTakenBySystem(shortcutNamed name: String) -> Bool { assigned.contains(name) && takenBySystem.contains(name) }
    func canRegister(shortcutNamed name: String) -> Bool {
        probed.append(name)
        return !failing.contains(name)
    }
    func setRegistered(_ registered: Bool, shortcutNamed name: String) { self.registered[name] = registered }
}

struct TestError: Error {}

/// A mutable, main-actor home for a session that a test edits while an operation is in flight.
@MainActor
final class SessionBox {
    var session: DocumentSession

    init(_ session: DocumentSession) {
        self.session = session
    }
}

extension Result {
    var failureValue: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}
