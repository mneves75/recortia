import Domain
import Foundation
import Observation

/// Reopen Closed Capture (B-6, decisions 2026-11-21): the document of the most recently closed
/// editor, without its undo history, in memory only. It is never written to disk, preferences,
/// the pasteboard or a log. The slot owns the pixels of the kept document's assets and releases
/// them when a newer close replaces it, `lifetime` after the close, or on quit (`clear`). A
/// document whose masking is pending or failed unread is never kept (`EditorModel.isKeptOnClose`).
/// The slot is not a window: it never affects presence or the quit-after-last-window decision.
/// `specs/tla/ClosedCaptureSlot.tla` describes every step.
@MainActor
@Observable
public final class ClosedCaptureSlot {
    /// How long a closed editor's document can be reopened.
    public static let lifetime: Duration = .seconds(10 * 60)

    private struct Kept {
        let session: DocumentSession
        let deadline: Duration
    }

    private var kept: Kept?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private let assets: any ImageAssetService
    @ObservationIgnored private let clock: any FeatureClock

    public init(assets: any ImageAssetService, clock: any FeatureClock) {
        self.assets = assets
        self.clock = clock
    }

    public var isEmpty: Bool { timeLeft <= .zero }

    private var timeLeft: Duration { kept.map { $0.deadline - clock.uptime() } ?? .zero }

    /// Closes `editor`. Its document replaces the kept one, whose pixels are released; a document
    /// that may not be kept closes as `EditorModel.close()` does and leaves the slot empty, so an
    /// older document never comes back in place of the one just closed.
    public func close(_ editor: EditorModel) {
        guard !editor.isClosed else { return }
        let document = editor.closeKeepingDocument()
        clear()
        guard let document else { return }
        kept = Kept(session: document, deadline: clock.uptime() + Self.lifetime)
        expiry = Task { [weak self, clock] in
            while let timeLeft = self?.timeLeft, timeLeft > .zero {
                do { try await clock.sleep(for: timeLeft) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    /// Empties the slot and hands over the kept document: its pixels now belong to the caller,
    /// which opens it in an editor. An expired document is released instead, and nil returned.
    public func take() -> DocumentSession? {
        guard !isEmpty else {
            clear()
            return nil
        }
        return empty()
    }

    /// Empties the slot and releases the kept document's pixels (timeout, replacement, quit).
    public func clear() {
        guard let session = empty() else { return }
        for id in session.document.assets.keys { assets.release(id) }
    }

    private func empty() -> DocumentSession? {
        expiry?.cancel()
        expiry = nil
        defer { kept = nil }
        return kept?.session
    }
}
