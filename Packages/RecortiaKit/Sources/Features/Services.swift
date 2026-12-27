import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform

// Service boundaries the app's composition root fulfils (SPEC.md §6). Each protocol covers one
// external or nondeterministic boundary so the feature models stay testable without the app.
// The protocols are main-actor isolated: models call them from the UI actor, and adapters that
// wrap Imaging/MacPlatform actors or `@concurrent` functions do the off-main work themselves.
// In-memory fakes live only in the FeaturesTests target.

// MARK: - Capture

@MainActor
public protocol CaptureService: AnyObject {
    /// Connected displays in desktop space. Cheap and synchronous (DesktopGeometry.displays()).
    func displays() -> [DisplayInfo]
    /// Shareable on-screen windows for the chooser, excluding Recortia's own windows.
    func windows() async throws(CaptureError) -> [WindowInfo]
    /// One-shot still capture of `target`; Recortia's overlay, editor, and pin windows are excluded.
    func capture(_ target: CaptureTarget, showsCursor: Bool, includesShadow: Bool) async throws(CaptureError)
        -> (CGImage, CaptureGeometry)
    /// Drops any short-lived window-list cache (G-05).
    func invalidateContentCache()
}

public extension CaptureService {
    func invalidateContentCache() {}
}

@MainActor
public protocol ScreenPermissionService: AnyObject {
    /// Preflight only; never prompts.
    var isGranted: Bool { get }
    /// Requests access just in time, showing the OS flow when the system allows it.
    func request() async -> Bool
}

@MainActor
public protocol AccessibilityPermissionService: AnyObject {
    /// Whether the process is trusted for Accessibility (automatic scrolling only).
    var isTrusted: Bool { get }
    /// Shows the OS prompt. Called only after the user opts into automatic scrolling or element
    /// snapping in Settings.
    func requestWithPrompt()
}

/// Interface element frames for region snapping (FR-02, B-7, ADR-010). It only checks
/// Accessibility and never requests it, and it reads no text: `InterfaceElementReading` has no
/// field for any.
@MainActor
public protocol InterfaceElementFrameService: AnyObject {
    /// The element frames of the app that owns the frontmost of `windows` under the pointer, read
    /// off the main actor within `ElementSnapping.Limits.standard`. Nil when Accessibility is not
    /// granted, no listed window is under the pointer, or the app cannot be read.
    func frames(under windows: [WindowInfo]) async -> ElementSnapping.Walk?
}

// MARK: - Assets and import

@MainActor
public protocol ImageAssetService: AnyObject {
    /// Bounded decode of PNG/JPEG bytes and registration in the image store (IO-01).
    func importImage(_ data: Data, origin: AssetOrigin) async throws(ImportError) -> ImageAssetInfo
    /// Canonicalizes a captured image and registers it with its capture geometry.
    func registerCapture(_ image: CGImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo
    /// Registers a capture already canonicalized into an independently backed raster.
    func registerCapture(_ image: DecodedImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo
    /// Registers a stitched scrolling capture; `partialReason` is non-nil for an accepted partial
    /// result, `pointPixelScale` is its pixels per point.
    func registerStitched(_ image: CGImage, partialReason: ScrollPartialReason?, pointPixelScale: Double)
        async throws(ImportError) -> ImageAssetInfo
    /// Registers an already sanitized rendered raster (e.g., reopening a Pin in the editor, G-10).
    func registerSanitized(_ image: CGImage) async throws(ImportError) -> ImageAssetInfo
    /// Releases an asset's pixels when no document references it any more.
    func release(_ id: AssetID)
}

public extension ImageAssetService {
    func registerCapture(_ image: DecodedImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo {
        try await registerCapture(image.image, geometry: geometry)
    }

    func registerSanitized(_ image: CGImage) async throws(ImportError) -> ImageAssetInfo {
        try await registerStitched(image, partialReason: nil, pointPixelScale: 1)
    }
}

@MainActor
public protocol ImageInputService: AnyObject {
    /// Reads a local file within ImportLimits; never follows remote URLs.
    func readFile(at url: URL) async throws(ImportError) -> Data
    /// Reads image data from the general pasteboard within ImportLimits. Called only for an
    /// explicit Paste (no polling).
    func readPasteboardImage() throws(ImportError) -> Data?
}

// MARK: - Render and export

@MainActor
public protocol GitHubUploadService: AnyObject {
    /// `isLive` is true while the consent and document that authorized this upload still hold;
    /// it is checked before every authenticated request, lookups included. `isCurrent` repeats
    /// that check immediately before the image is sent and marks the export committed.
    func upload(
        _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
        isLive: @escaping @MainActor @Sendable () -> Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws(GitHubUploadFailure) -> URL
}

@MainActor
public protocol GitHubCredentialService: AnyObject {
    func store(_ token: GitHubToken, for destination: GitHubDestination) throws(GitHubUploadFailure)
    func remove(for destination: GitHubDestination) throws(GitHubUploadFailure)
}

@MainActor
public protocol RenderService: AnyObject {
    /// Full sanitized, flattened output (SPEC §8) at `scale` × document.resizeScale.
    func render(_ document: Document, scale: Double) async throws -> CGImage
    /// Sanitized raster layers, masks, and cosmetic effects only; used under the live annotation layer.
    func renderBase(_ document: Document, scale: Double) async throws -> CGImage
}

/// Failure reported by the export pipeline adapter, already mapped to the domain category.
public struct ExportServiceError: Error, Hashable, Sendable {
    public let failure: ExportFailure

    public init(_ failure: ExportFailure) {
        self.failure = failure
    }
}

@MainActor
public protocol ExportService: AnyObject {
    /// Sanitizes, renders, and encodes one immutable snapshot of `session` (ExportPipeline).
    func makeSnapshot(of session: DocumentSession, options: ExportOptions, date: Date) async throws(ExportServiceError)
        -> ShareSnapshot
    /// Encodes a pin's sanitized raster fresh under the pin's export identity (ExportPipeline).
    func makeSnapshot(
        ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> ShareSnapshot
    /// Renders once and slices the sanitized raster into `sliceCount` (`2...4`) carousel snapshots (FR-13).
    func makeCarouselSnapshots(
        of session: DocumentSession, sliceCount: Int, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> [ShareSnapshot]
}

extension ExportService {
    public func makeCarouselSnapshots(
        of session: DocumentSession, sliceCount: Int, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> [ShareSnapshot] {
        throw ExportServiceError(.renderFailed)
    }
}

@MainActor
public protocol ClipboardSinkService: AnyObject {
    /// Replaces the clipboard with the snapshot's sanitized PNG only after encoding succeeded.
    func write(_ snapshot: ShareSnapshot) throws(SinkError)
}

@MainActor
public protocol PrintSinkService: AnyObject {
    /// Shows the system print panel for the snapshot's sanitized PNG, attached to the editor of
    /// `snapshot.documentID`, and returns once it is shown (B-9a).
    func present(_ snapshot: ShareSnapshot) throws(SinkError)
}

@MainActor
public protocol FileSinkService: AnyObject {
    /// Atomic save to a user-chosen URL. `overwrite` is true only after the user confirmed it.
    func save(_ snapshot: ShareSnapshot, to url: URL, overwrite: Bool) async throws(SinkError) -> URL
    /// Atomic save with a collision-free name inside a previously authorized folder.
    func saveUnique(_ snapshot: ShareSnapshot, in folder: URL) async throws(SinkError) -> URL
}

public enum DragDeliveryOutcome: Hashable, Sendable {
    /// The receiving app took the complete file.
    case delivered
    /// The user canceled the drag before any receiver accepted it.
    case canceledByUser
}

@MainActor
public protocol DragSinkService: AnyObject {
    /// Offers the snapshot as a file promise and returns once the drag session ends. The sink
    /// must not start a drag, or write the promised file, after `lease` is revoked, and revokes it
    /// in the same turn that ends the offer.
    func deliver(_ snapshot: ShareSnapshot, lease: ExportLease) async throws(SinkError) -> DragDeliveryOutcome
    /// Withdraws a pending offer (its lease was revoked); `deliver` then returns `.canceledByUser`.
    func dismiss()
    /// Tells the person about a partial file that the outcome of the export does not name.
    func reportLeftover(_ name: String)
}

@MainActor
public protocol SaveFolderService: AnyObject {
    /// Resolves the preferred save folder bookmark to an existing folder, or nil when it cannot be
    /// resolved or no longer names a folder. A stale bookmark (the folder moved or was renamed)
    /// still resolves, and the stored bookmark is renewed.
    func resolveFolder(bookmark: Data) -> URL?
}

// MARK: - OCR and QR

@MainActor
public protocol TextRecognitionService: AnyObject {
    func supportedLanguages() async -> [Locale.Language]
    func recognize(_ image: CGImage, languages: [Locale.Language]) async throws -> OCRResult
}

@MainActor
public protocol QRDecodingService: AnyObject {
    func decode(_ image: CGImage) async throws -> [QRPayload]
}

/// Finds e-mail addresses and phone numbers in a new capture for automatic masking (FR-06), and
/// text lines for text-only redaction (A-6). The live service reads the asset's pixels inside
/// Imaging; Features receives only rectangles.
@MainActor
public protocol SensitiveTextService: AnyObject {
    /// Whole-pixel rectangles of `asset`'s source pixels that show an e-mail address or a phone
    /// number. Throws when any part of the image could not be read, and on cancellation, so a
    /// partial result is never returned as complete.
    func sensitiveRegions(in asset: ImageAssetInfo) async throws -> [PixelRect]

    /// Whole-pixel rectangles of `asset`'s source pixels, one per text line recognized inside
    /// `area`, padded like `sensitiveRegions` and inside `area`. The source pixels in `hidden`, those
    /// under existing secure masks, are filled before recognition reads anything, so the answer
    /// cannot reveal what they hide. Throws as `sensitiveRegions` does.
    func textLineRegions(in asset: ImageAssetInfo, within area: PixelRect, hiding hidden: [PixelRect]) async throws
        -> [PixelRect]
}

// MARK: - Scrolling capture

@MainActor
public protocol ScrollFrameSourceService: AnyObject {
    /// Starts one bounded stream for `target`. Only called during an explicit scrolling session.
    func start(_ target: CaptureTarget) async throws(CaptureError)
    /// The next stable viewport frame. Throws `.canceled` after `stop()`, `.targetUnavailable` when
    /// the target disappears, `.permissionDenied` on revocation, and `.displayChanged` on reconfiguration.
    func nextFrame() async throws(CaptureError) -> CGImage
    /// Ends the stream and releases frame buffers. Idempotent.
    func stop()
}

@MainActor
public protocol ScrollStitchService: AnyObject {
    /// Discards all accepted frames and starts a new stitch along `direction`.
    func reset(direction: ScrollCaptureDirection)
    /// Offers a frame to the stitcher; matching runs off the main actor in the adapter.
    func append(_ frame: CGImage, elapsed: Duration) async -> ScrollAppendResult
    var acceptedFrameCount: Int { get }
    /// The stitched image's size, as assembled (wide for a horizontal stitch).
    var outputSize: PixelSize { get }
    /// Length along the scroll direction of the band fixed at the end of every view, such as a footer.
    var fixedEndLength: Int { get }
    /// True once content was accepted and the latest frames kept arriving unchanged: the page
    /// stopped moving, which in automatic mode means it ended.
    var endOfPageDetected: Bool { get }
    /// The stitch scaled to at most `maxLength` pixels along its scroll direction.
    func preview(maxLength: Int) async -> CGImage?
    func assemble() async throws -> CGImage
}

public enum AutoScrollStep: Hashable, Sendable {
    case scrolled
    case reachedEnd
    /// The target or focus changed; synthetic scrolling must stop immediately.
    case targetLost
}

@MainActor
public protocol AutoScrollService: AnyObject {
    /// Sends one minimal scroll action to the chosen target that reveals more of the page in
    /// `direction`: below, or to the right (Accessibility, automatic mode only).
    func step(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> AutoScrollStep
    func stop()
    /// Whether the target's scroll area reports that it is at its end in `direction`; nil when it
    /// cannot tell.
    func isAtEnd(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> Bool?
}

// MARK: - System

@MainActor
public protocol LoginItemService: AnyObject {
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
}

/// One short sound for a completed capture (FR-01, A-12): a system sound, silent when the system's
/// interface sound effects are off. Never records anything.
@MainActor
public protocol CaptureSoundService: AnyObject {
    func playCaptureSound()
}

@MainActor
public protocol FeatureClock: AnyObject {
    func now() -> Date
    /// Monotonic time since an arbitrary origin, for measuring durations: unlike `now()`, a
    /// wall-clock correction does not move it.
    func uptime() -> Duration
    /// Suspends for `duration`; throws `CancellationError` when the calling task is canceled.
    func sleep(for duration: Duration) async throws
}

private let uptimeOrigin = ContinuousClock.now

extension FeatureClock {
    /// The continuous clock `Task.sleep(for:)` uses, so measured time and sleeps agree.
    public func uptime() -> Duration { ContinuousClock.now - uptimeOrigin }
}

/// Key–value storage for the single preferences blob. `UserDefaults` conforms in production.
@MainActor
public protocol PreferenceStorage: AnyObject {
    func preferenceData(forKey key: String) -> Data?
    func setPreferenceData(_ data: Data?, forKey key: String)
}

extension UserDefaults: PreferenceStorage {
    public func preferenceData(forKey key: String) -> Data? { data(forKey: key) }

    public func setPreferenceData(_ data: Data?, forKey key: String) {
        if let data { set(data, forKey: key) } else { removeObject(forKey: key) }
    }
}

/// Authenticates the preferences blob Recortia wrote itself. Recortia is not sandboxed, so any
/// same-user process can rewrite its preferences domain; the secret behind the seal lives where
/// such a process cannot read, replace, or roll back (the data-protection keychain, under the
/// app's provisioned keychain access group, in production).
@MainActor
public protocol PreferenceIntegrityService: AnyObject {
    /// True when this installation has an active seal secret that has already sealed preferences.
    var hasActiveSeal: Bool { get }
    /// A seal for `data`, or nil when the secret is unavailable.
    func seal(_ data: Data) -> Data?
    func verify(_ data: Data, seal: Data) -> Bool
}

extension PreferenceIntegrityService {
    public var hasActiveSeal: Bool { false }
}

/// Best-effort check whether a global shortcut can be registered with the system.
@MainActor
public protocol ShortcutRegistry: AnyObject {
    /// The keys assigned to the shortcut, nil without any. Equal values are the same combination.
    func keys(ofShortcutNamed name: String) -> AnyHashable?
    /// True when an enabled macOS shortcut (System Settings › Keyboard) uses the same keys.
    func isTakenBySystem(shortcutNamed name: String) -> Bool
    /// Returns false when registration failed (for example, another app holds the combination).
    func canRegister(shortcutNamed name: String) -> Bool
    /// Registers (true) or holds (false) the shortcut without changing its assignment.
    func setRegistered(_ registered: Bool, shortcutNamed name: String)
}
