import AppKit
import AudioToolbox
import Domain
import Features
import Imaging
import MacPlatform
import os

// Live adapters from the Features service protocols to the Imaging and MacPlatform
// implementations. Heavy work (decode, render, encode, file I/O, capture) runs off the main
// actor inside the adapted types or in the `@concurrent` helpers below.

// MARK: - Capture and permissions

final class LiveCaptureService: CaptureService {
    private let service = ScreenCaptureService()

    func displays() -> [DisplayInfo] { DesktopGeometry.displays() }

    func windows() async throws(CaptureError) -> [WindowInfo] {
        try await service.windows()
    }

    func capture(_ target: CaptureTarget, showsCursor: Bool, includesShadow: Bool) async throws(CaptureError)
        -> (CGImage, CaptureGeometry)
    {
        // Recortia's own windows are always excluded by the service.
        try await service.capture(
            target, showsCursor: showsCursor, includesShadow: includesShadow, excludingWindowNumbers: [])
    }

    func invalidateContentCache() {
        let service = self.service
        Task { await service.invalidateContentCache() }
    }
}

final class LiveScreenPermission: ScreenPermissionService {
    var isGranted: Bool { ScreenPermission.isGranted }

    func request() async -> Bool { ScreenPermission.request() }
}

final class LiveAccessibilityPermission: AccessibilityPermissionService {
    var isTrusted: Bool { AccessibilityPermission.isTrusted }

    func requestWithPrompt() { AccessibilityPermission.requestWithPrompt() }
}

// MARK: - Assets, input, render, export

final class LiveImageAssets: ImageAssetService {
    let store: ImageStore

    init(store: ImageStore) {
        self.store = store
    }

    func importImage(_ data: Data, origin: AssetOrigin) async throws(ImportError) -> ImageAssetInfo {
        let decoded = try await Self.decode(data)
        return await store.insert(decoded, origin: origin)
    }

    func registerCapture(_ image: CGImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo {
        let decoded = try await Self.canonicalize(image)
        return await registerCapture(decoded, geometry: geometry)
    }

    func registerCapture(_ image: DecodedImage, geometry: CaptureGeometry) async -> ImageAssetInfo {
        await store.insert(image, origin: .captured(geometry))
    }

    func registerStitched(_ image: CGImage, partialReason: ScrollPartialReason?, pointPixelScale: Double)
        async throws(ImportError) -> ImageAssetInfo
    {
        let decoded = try await Self.canonicalize(image)
        return await store.insert(
            decoded, origin: .scrollCapture(partialReason: partialReason, pointPixelScale: pointPixelScale))
    }

    func registerSanitized(_ image: CGImage) async throws(ImportError) -> ImageAssetInfo {
        let decoded = try await Self.canonicalize(image)
        return await store.insert(decoded, origin: .pasted)
    }

    func release(_ id: AssetID) {
        Task { await store.remove(id) }
    }

    @concurrent private static func decode(_ data: Data) async throws(ImportError) -> DecodedImage {
        try ImageDecoder.decode(data)
    }

    @concurrent private static func canonicalize(_ image: CGImage) async throws(ImportError) -> DecodedImage {
        try ImageDecoder.canonicalize(image)
    }
}

final class LiveImageInput: ImageInputService {
    func readFile(at url: URL) async throws(ImportError) -> Data {
        try await Self.read(url)
    }

    func readPasteboardImage() throws(ImportError) -> Data? { try ImageInput.readPasteboard(.general) }

    @concurrent private static func read(_ url: URL) async throws(ImportError) -> Data {
        try ImageInput.readFile(at: url)
    }
}

final class LiveRenderer: RenderService {
    private let renderer: PrivacyRenderer

    init(store: ImageStore) {
        renderer = PrivacyRenderer(store: store)
    }

    func render(_ document: Document, scale: Double) async throws -> CGImage {
        try await renderer.render(document, scale: scale)
    }

    func renderBase(_ document: Document, scale: Double) async throws -> CGImage {
        try await renderer.renderBase(document, scale: scale)
    }
}

final class LiveExporter: ExportService {
    private let pipeline: ExportPipeline

    init(store: ImageStore) {
        pipeline = ExportPipeline(renderer: PrivacyRenderer(store: store))
    }

    func makeSnapshot(of session: DocumentSession, options: ExportOptions, date: Date) async throws(ExportServiceError)
        -> ShareSnapshot
    {
        do {
            return try await pipeline.snapshot(of: session, options: options, date: date)
        } catch {
            throw ExportServiceError(Self.failure(for: error))
        }
    }

    func makeSnapshot(
        ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> ShareSnapshot {
        do {
            return try await pipeline.snapshot(
                ofPinned: image, exportID: exportID, privacyEpoch: privacyEpoch, options: options, date: date)
        } catch {
            throw ExportServiceError(Self.failure(for: error))
        }
    }

    func makeCarouselSnapshots(
        of session: DocumentSession, sliceCount: Int, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> [ShareSnapshot] {
        do {
            return try await pipeline.carouselSnapshots(
                of: session, sliceCount: sliceCount, options: options, date: date)
        } catch {
            throw ExportServiceError(Self.failure(for: error))
        }
    }

    static func failure(for error: ExportError) -> ExportFailure {
        switch error {
        // Refused options are the pipeline's admission check: reported as an encode failure.
        case .encodingFailed, .invalidOptions: .encodeFailed
        case .render(.budgetExceeded): .budgetExceeded
        case .render: .renderFailed
        }
    }
}

// MARK: - Sinks

final class LiveClipboard: ClipboardSinkService {
    func write(_ snapshot: ShareSnapshot) throws(SinkError) {
        try ClipboardSink(pasteboard: .general).write(snapshot)
    }
}

/// Shows the print panel as a sheet on the editor whose export it is (B-9a).
final class LivePrinter: PrintSinkService {
    func present(_ snapshot: ShareSnapshot) throws(SinkError) {
        let operation = try PrintSink.operation(for: snapshot)
        guard
            let window = NSApp.windows.first(where: {
                ($0.windowController as? EditorWindowController)?.model.document.id == snapshot.documentID
            }), window.attachedSheet == nil
        else { throw .printFailed }
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
}

final class LiveFiles: FileSinkService {
    func save(_ snapshot: ShareSnapshot, to url: URL, overwrite: Bool) async throws(SinkError) -> URL {
        try await Self.save(snapshot, url, overwrite)
    }

    func saveUnique(_ snapshot: ShareSnapshot, in folder: URL) async throws(SinkError) -> URL {
        try await Self.saveUnique(snapshot, folder)
    }

    @concurrent private static func save(_ snapshot: ShareSnapshot, _ url: URL, _ overwrite: Bool)
        async throws(SinkError) -> URL
    {
        try FileSink().save(snapshot, to: url, overwrite: overwrite)
    }

    @concurrent private static func saveUnique(_ snapshot: ShareSnapshot, _ folder: URL) async throws(SinkError)
        -> URL
    {
        try FileSink().saveUnique(snapshot, in: folder)
    }
}

final class LiveSaveFolders: SaveFolderService {
    private let refresh: @MainActor (_ stale: Data, _ fresh: Data) -> Void

    /// `refresh` receives a renewed bookmark when the stored one resolved but had gone stale.
    init(refresh: @escaping @MainActor (_ stale: Data, _ fresh: Data) -> Void = { _, _ in }) {
        self.refresh = refresh
    }

    /// Renews a stale stored bookmark in `settings`, unless the person chose another folder meanwhile.
    static func storing(in settings: SettingsStore) -> LiveSaveFolders {
        LiveSaveFolders { stale, fresh in
            guard settings.preferences.preferredSaveFolderBookmark == stale else { return }
            settings.update { $0.preferredSaveFolderBookmark = fresh }
        }
    }

    func resolveFolder(bookmark: Data) -> URL? {
        var stale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil,
                bookmarkDataIsStale: &stale)
        else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        // Stale means the folder moved or was renamed, not that access ended: use the URL it
        // resolved to and renew the stored bookmark. A Task, because callers include SwiftUI
        // view bodies, which must not change settings while they render.
        // If renewal fails, the resolved URL is still used and the next resolve tries again;
        // the stored bookmark stays valid for the folder's old identity until then.
        if stale, let fresh = try? url.bookmarkData() {
            Task { refresh(bookmark, fresh) }
        }
        return url
    }
}

// MARK: - System

final class LiveLoginItem: LoginItemService {
    var isEnabled: Bool { LoginItem.isEnabled }

    func setEnabled(_ enabled: Bool) throws { try LoginItem.set(enabled) }
}

extension KeychainPreferenceIntegrity: @retroactive PreferenceIntegrityService {}

extension SparkleUpdateService: @retroactive UpdateService {}

/// The system's Tink sound through System Sound Services, registered as an interface sound so it
/// follows the alert volume and stays silent while "Play user interface sound effects" is off.
/// No bundled audio, no microphone.
final class LiveCaptureSound: CaptureSoundService {
    private var soundID: SystemSoundID?

    func playCaptureSound() {
        guard let id = soundID ?? register() else { return }
        AudioServicesPlaySystemSound(id)
    }

    private func register() -> SystemSoundID? {
        var id: SystemSoundID = 0
        let url = URL(fileURLWithPath: "/System/Library/Sounds/Tink.aiff") as CFURL
        let created = AudioServicesCreateSystemSoundID(url, &id)
        guard created == noErr else {
            Logger(subsystem: "dev.mvneves.Recortia", category: "sound").error(
                "capture sound unavailable: \(created, privacy: .public)")
            return nil
        }
        var isInterfaceSound: UInt32 = 1
        let marked = AudioServicesSetProperty(
            kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size), &id,
            UInt32(MemoryLayout<UInt32>.size), &isInterfaceSound)
        guard marked == noErr else {
            // Unmarked, it would play even with interface sound effects off.
            Logger(subsystem: "dev.mvneves.Recortia", category: "sound").error(
                "capture sound not marked as an interface sound: \(marked, privacy: .public)")
            AudioServicesDisposeSystemSoundID(id)
            return nil
        }
        soundID = id
        return id
    }
}
