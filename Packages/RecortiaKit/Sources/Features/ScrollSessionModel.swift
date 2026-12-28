import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform
import Observation

public enum ScrollMode: Hashable, Sendable {
    case manual
    case automatic
}

/// Drives `ScrollState` over a frame source, a stitcher, and an optional auto scroller (FR-10).
///
/// The session stitches along `direction`, read from Settings when the area is chosen and
/// changeable only until Start: down by default, or to the right for a wide page.
///
/// Manual scrolling always works. Automatic scrolling runs only when the user enabled it and the
/// process is trusted for Accessibility; otherwise the session explains why and stays manual.
/// Ambiguous matches pause instead of appending, a reached limit ends collection into review
/// with a partial reason, and target loss, display change, or permission revocation stop the
/// stream immediately. Frames that arrive after Stop or Cancel are dropped.
///
/// Endings that do not depend on a frame arriving run on the injected clock: the 2-minute limit
/// counts from Start, paused time included, and in automatic mode a scroll step that exposes
/// nothing new within `automaticSettleInterval` counts as the page not moving (the capture
/// stream delivers no frame for unchanged content). After `ScrollStitcher.endOfPageStationaryFrames`
/// consecutive stationary frames or unanswered steps the page stopped moving: complete only if the
/// target confirms its scroll area is at its end, and partial (`.stoppedMoving`) otherwise. Manual mode only raises `pageEndLikely`, since a reader may simply stop.
@MainActor
@Observable
public final class ScrollSessionModel {
    public enum Notice: Hashable, Sendable {
        case screenPermissionDenied
        /// Automatic scrolling is enabled in Settings but Accessibility is not granted.
        case automaticNeedsAccessibility
        /// Accessibility was revoked mid-session; the session continues manually.
        case accessibilityRevoked
        /// The stitched image could not be assembled within its budget.
        case assemblyFailed
    }

    /// Longest side of the review's preview, along the scroll direction.
    static let previewMaxLength = 2_000

    public var state: ScrollState { machine.phase }
    public var mode: ScrollMode { machine.isAutomaticMode ? .automatic : .manual }
    public private(set) var direction: ScrollCaptureDirection = .vertical
    public private(set) var notice: Notice?
    public private(set) var target: CaptureTarget?
    public private(set) var acceptedFrames = 0
    public private(set) var outputSize = PixelSize(width: 0, height: 0)
    /// Output rows (columns, horizontally) where one accepted frame joins the next, for the
    /// review's seam markers.
    public private(set) var seams: [Int] = []
    public private(set) var partialReason: ScrollPartialReason?
    public private(set) var preview: CGImage?
    /// Manual mode: the page stopped moving, so it may have ended. A hint only; the user stops.
    public private(set) var pageEndLikely = false

    /// Automatic mode: how long after a scroll step a new frame must arrive before the step
    /// counts as exposing nothing new.
    static let automaticSettleInterval: Duration = .milliseconds(1_500)
    static let maxDuration = ScrollLimits.default.maxDuration

    /// Receives the accepted capture and whether its e-mail addresses and phone numbers are to be
    /// masked before it is shown (FR-06), read once when the document is created.
    @ObservationIgnored public var onAccepted: ((DocumentSession, _ masksSensitiveText: Bool) -> Void)?

    @ObservationIgnored private let frames: any ScrollFrameSourceService
    @ObservationIgnored private let stitcher: any ScrollStitchService
    @ObservationIgnored private let autoScroller: (any AutoScrollService)?
    @ObservationIgnored private let accessibility: any AccessibilityPermissionService
    @ObservationIgnored private let screenPermission: any ScreenPermissionService
    @ObservationIgnored private let assets: any ImageAssetService
    @ObservationIgnored private let clock: any FeatureClock
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let diagnostics: (any DiagnosticsSink)?
    private var machine = ScrollSessionStateMachine<UUID>()
    /// `clock.uptime()` at Start; durations never use the wall clock.
    @ObservationIgnored private var startedAt: Duration?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var unansweredSteps = 0
    /// How often in a row a view showed nothing new and the target said that its page is at the end. Not 0
    /// while the last answer was that: then no step is sent, whatever view was still waiting.
    @ObservationIgnored private var endAnswers = 0
    /// The views that showed nothing new since the page got a new reason to move: it grew at its end, or a step
    /// was still under way. Nil without one. The stitcher also counts those from before, and with them the next
    /// one would pass for a page that ignored three steps.
    @ObservationIgnored private var stillViews: Int?
    @ObservationIgnored private var rejectedAppendPartial: ScrollPartialReason?
    /// A view was dropped while paused, and none since shows that the page is back at the last joined one.
    @ObservationIgnored private var missedView = false

    public init(
        frames: any ScrollFrameSourceService, stitcher: any ScrollStitchService, autoScroller: (any AutoScrollService)?,
        accessibility: any AccessibilityPermissionService, screenPermission: any ScreenPermissionService,
        assets: any ImageAssetService, clock: any FeatureClock, settings: SettingsStore,
        diagnostics: (any DiagnosticsSink)? = nil
    ) {
        self.frames = frames
        self.stitcher = stitcher
        self.autoScroller = autoScroller
        self.accessibility = accessibility
        self.screenPermission = screenPermission
        self.assets = assets
        self.clock = clock
        self.settings = settings
        self.diagnostics = diagnostics
    }

    public var isPartial: Bool { partialReason != nil }

    /// Accept needs a shown preview (the person reviews the seams first), no Accept in progress,
    /// and no failed assembly: a stitch over its budget fails the same way again, so the person
    /// discards instead of retrying.
    public var canAccept: Bool { machine.canAccept }

    /// An Accept in progress makes Discard unavailable until it settles: a confirmed Discard never
    /// races an assembly that may already be opening an editor.
    public var canDiscard: Bool { machine.canDiscard }

    /// The review is still drawing its preview.
    public var isPreparingPreview: Bool { machine.isPreparingPreview }

    // MARK: Commands

    /// Checks screen permission just in time and moves to target selection. Cancel the calling task
    /// to withdraw a start whose selection is not up yet, such as when the screen locks.
    @discardableResult
    public func begin() async -> Bool {
        guard !Task.isCancelled, machine.prepareBeginReset() else { return false }
        // A step in flight when the last session ended may have left a scroller for its target.
        autoScroller?.stop()
        resetProgress()
        notice = nil
        let isGranted = screenPermission.isGranted
        diagnostics?.record(.permissionStatus(permission: .screenRecording, granted: isGranted))
        if !isGranted {
            let granted = await screenPermission.request()
            diagnostics?.record(.permissionStatus(permission: .screenRecording, granted: granted))
            guard granted else {
                notice = .screenPermissionDenied
                return false
            }
            guard !Task.isCancelled, state == .idle else { return false }
        }
        return machine.beginSession(id: UUID())
    }

    public func chooseTarget(_ target: CaptureTarget) {
        guard state == .selecting else { return }
        self.target = target
        var isAutomatic = false
        direction = settings.preferences.scrollCaptureDirection
        if settings.preferences.automaticScrollingEnabled {
            let isTrusted = accessibility.isTrusted
            diagnostics?.record(.permissionStatus(permission: .accessibility, granted: isTrusted))
            if isTrusted, autoScroller != nil {
                isAutomatic = true
            } else {
                notice = .automaticNeedsAccessibility
            }
        }
        machine.chooseTarget(isAutomatic: isAutomatic)
    }

    /// Picks the scroll direction before Start and remembers it for the next session.
    public func chooseDirection(_ direction: ScrollCaptureDirection) {
        guard state == .armed else { return }
        self.direction = direction
        settings.update { $0.scrollCaptureDirection = direction }
    }

    public func start() {
        guard state == .armed, let target, let id = machine.sessionID else { return }
        autoScroller?.stop()  // every session scrolls with a scroller made for its own target
        guard machine.startCollection() else { return }
        let started = clock.uptime()
        startedAt = started
        let deadline = started + Self.maxDuration
        task = Task { [weak self] in await self?.collect(target, id: id) }
        deadlineTask = Task { [weak self, clock] in
            while !Task.isCancelled {
                let remaining = deadline - clock.uptime()
                if remaining <= .zero { break }
                do { try await clock.sleep(for: remaining) } catch { return }
            }
            guard !Task.isCancelled, clock.uptime() >= deadline else { return }
            self?.deadlineReached(id: id)
        }
    }

    /// Pauses appending. The stream keeps running; frames that arrive while paused are dropped, but
    /// for the first: the page is still where the session started, and no later frame shows it.
    public func pause() {
        guard machine.pause() else { return }
        settleTask?.cancel()
        autoScroller?.stop()
    }

    /// Resumes appending; in automatic mode Recortia scrolls again rather than waiting for the
    /// page to change by itself. Before the first frame there is nothing to scroll away from: that
    /// frame starts the scrolling.
    public func resume() {
        guard machine.resume() else { return }
        guard mode == .automatic, acceptedFrames > 0, let target, let id = machine.sessionID else { return }
        (unansweredSteps, endAnswers, stillViews) = (0, 0, nil)
        settleTask?.cancel()
        startStep(target, id: id)
    }

    /// Ends collection and opens the review. Stopping while paused on an ambiguous match keeps
    /// that reason as the partial label.
    public func stop() {
        switch state {
        case .collecting:
            finishCollecting(partial: rejectedAppendPartial)
        case .paused(let reason):
            finishCollecting(partial: reason == .userPaused ? rejectedAppendPartial : .ambiguous(reason))
        default:
            break
        }
    }

    public func cancel() {
        guard state.isActive else { return }
        let (_, shouldStopStream) = machine.cancel()
        tearDown(shouldStopStream: shouldStopStream)
    }

    /// Discards the review, or an active capture; refused while an Accept assembles (`canDiscard`).
    public func discard() {
        let (canceled, shouldStopStream) = machine.discard()
        guard canceled else { return }
        tearDown(shouldStopStream: shouldStopStream)
    }

    /// Stops a session that is selecting or capturing at once, for events the app observes:
    /// screen lock, display reconfiguration, permission revocation, or target loss (FR-10, PERM-02).
    ///
    /// The stream and the auto scroller stop, every timer is released, the stitch is discarded,
    /// and the session fails with `failure`. Nothing captured is kept: the interruption was not
    /// the user's choice, the domain has no partial reason for it, and after a lock or a
    /// revocation the frames should not outlive the capture. A session already in review has
    /// nothing running and keeps its result for the user to accept or discard.
    public func interrupt(because failure: ScrollFailure) {
        switch state {
        case .selecting, .armed, .collecting, .paused:
            fail(failure)
        default:
            break
        }
    }

    /// Cancels a session that is selecting or capturing when the Mac sleeps, preserving `.reviewing`.
    public func cancelForSleep() {
        let (canceled, shouldStopStream) = machine.cancelForSleep()
        guard canceled else { return }
        tearDown(shouldStopStream: shouldStopStream)
    }

    /// Reported by the app when the target window or display went away.
    public func targetLost() {
        let (failed, shouldStopStream) = machine.targetLost()
        guard failed else { return }
        tearDown(shouldStopStream: shouldStopStream)
    }

    public func accept() async {
        guard let id = machine.beginAccept() else { return }
        defer { machine.clearAccepting(for: id) }
        let reason = partialReason
        let image: CGImage
        let info: ImageAssetInfo
        do {
            image = try await stitcher.assemble()
            guard machine.sessionID == id, state == .reviewing else { return }
            info = try await assets.registerStitched(
                image, partialReason: reason,
                pointPixelScale: Self.pointPixelScale(of: image, on: target, direction: direction))
        } catch {
            guard machine.markAssemblyFailed(for: id) else { return }
            notice = .assemblyFailed
            return
        }
        guard machine.completeAccept(for: id, succeeded: true) else {
            assets.release(info.id)
            return
        }
        stitcher.reset(direction: direction)
        preview = nil
        let preferences = settings.preferences
        // A scrolling capture is a capture: it opens with the saved default framing.
        let document = Document(
            capture: info, windowBackground: .transparent, defaultFraming: preferences.defaultFraming)
        onAccepted?(DocumentSession(document: document), settings.autoRedactsSensitiveTextEffective)
    }

    func clearNotice() {
        if notice == .assemblyFailed {
            machine.clearAssemblyFailed()
        }
        notice = nil
    }

    /// Pixels per point of the stitched image, measured across the scroll direction (its width, or
    /// its height when it scrolled sideways): every frame spans the target at its display's scale.
    /// A target the display clips measures lower, which only makes automatic masking's sweep slower
    /// (it upsamples more, FR-06); 1 when it cannot be measured.
    static func pointPixelScale(
        of image: CGImage, on target: CaptureTarget?, direction: ScrollCaptureDirection
    ) -> Double {
        let frame: Rect<DesktopSpace>? =
            switch target {
            case .region(let rect, _): rect
            case .display(let display): display.frame
            case .window(let window): window.frame
            case nil: nil
            }
        let horizontal = direction == .horizontal
        guard let frame else { return 1 }
        let points = horizontal ? frame.height : frame.width
        guard points > 0 else { return 1 }
        let scale = Double(horizontal ? image.height : image.width) / points
        return scale.isFinite ? max(1, scale) : 1
    }

    // MARK: Collection

    private func collect(_ target: CaptureTarget, id: UUID) async {
        // A cancel, stop, or interrupt can land before this task first runs; never start a stream
        // for a session that already ended, and stop one whose session ended while it started.
        guard await startCollectionStream(target, id: id) else { return }
        while isCurrent(id), state == .collecting || machine.isPaused {
            let frame: CGImage
            do throws(CaptureError) {
                frame = try await frames.nextFrame()
            } catch {
                if isCurrent(id) { handle(error) }
                return
            }
            guard await processCollectedFrame(frame, target: target, id: id) else { return }
        }
    }

    private func startCollectionStream(_ target: CaptureTarget, id: UUID) async -> Bool {
        guard isCurrent(id) else { return false }
        do throws(CaptureError) {
            stitcher.reset(direction: direction)
            machine.setStreamOwner(id)
            try await frames.start(target)
            guard isCurrent(id) else {
                // A newer session's start replaced this stream; stopping now would stop that one.
                if machine.releaseLateStreamStartIfOwner(id) { frames.stop() }
                return false
            }
            machine.markStreamStarted()
            return true
        } catch {
            if isCurrent(id) { handle(error) }
            return false
        }
    }

    private func processCollectedFrame(_ frame: CGImage, target: CaptureTarget, id: UUID) async -> Bool {
        guard isCurrent(id) else { return false }
        // Paused: drop the frame, keep the stream (`pause`).
        guard state == .collecting || stitcher.acceptedFrameCount == 0 else {
            missedView = true
            return true
        }
        settleTask?.cancel()  // a frame answered the last scroll step

        let elapsed = elapsedSinceStart()
        let joins = stitcher.acceptedFrameCount > 0
        machine.beginAppend()
        let result = await stitcher.append(frame, elapsed: elapsed)
        machine.finishAppend(for: id)
        guard isCurrent(id) else { return false }

        if case .accepted(let offset) = result {
            acceptedFrames = stitcher.acceptedFrameCount
            outputSize = stitcher.outputSize
            // The new pixels end where the band fixed at the end of every view starts.
            if joins { seams.append(stitchedLength - stitcher.fixedEndLength - offset) }
        }
        // The newest view decides whether one is missing: a rejected one is, until a later view joins or
        // the page is back where the last joined one was.
        switch result {
        case .limitReached(let limit): rejectedAppendPartial = .limit(limit)
        case .ambiguous(let reason): rejectedAppendPartial = .ambiguous(reason)
        case .accepted, .stationary:
            missedView = false
            if case .ambiguous = rejectedAppendPartial { rejectedAppendPartial = nil }
        }
        if let finish = machine.consumePendingFinish() {
            handlePendingFinish(finish)
            return false
        }
        guard state == .collecting else {
            // Without a first view, Resume has nothing to scroll away from and would wait for good.
            if case .limitReached(let limit) = result, acceptedFrames == 0 {
                finishCollecting(partial: .limit(limit))
                return false
            }
            return machine.isPaused
        }
        guard applyStitchResult(result) else { return state == .collecting || machine.isPaused }
        switch await evaluateEndOfPage(target, id: id) {
        case .finished: return false
        case .skipAutoStep: return true
        case .proceed: break
        }
        if mode == .automatic { await autoStep(target, id: id) }
        return true
    }

    private enum EndOfPageOutcome {
        case proceed
        case skipAutoStep
        case finished
    }

    /// Stop landed during the append: its result is recorded, so freeze now. A view that was rejected before
    /// Stop is missing only if the one that was being matched did not join either.
    private func handlePendingFinish(_ finish: ScrollPendingFinish) {
        var partial = finish.partial ?? rejectedAppendPartial
        if case .ambiguous = partial { partial = rejectedAppendPartial }
        completeFinish(partial: partial, event: finish.event)
    }

    private func applyStitchResult(_ result: ScrollAppendResult) -> Bool {
        switch result {
        case .accepted:
            (unansweredSteps, endAnswers, stillViews) = (0, min(endAnswers, 1), nil)
            return true
        case .stationary:
            stillViews = machine.autoStepOwner == machine.sessionID ? 0 : stillViews.map { $0 + 1 }
            return true
        case .ambiguous(let reason):
            _ = machine.pauseAmbiguous(reason)
            return false
        case .limitReached(let limit):
            finishCollecting(partial: .limit(limit), event: .limitReached(limit))
            return false
        }
    }

    private func evaluateEndOfPage(_ target: CaptureTarget, id: UUID) async -> EndOfPageOutcome {
        pageEndLikely = stitcher.endOfPageDetected && mode == .manual
        let showsNothingNew =
            stitcher.endOfPageDetected
            && (stillViews ?? .max) >= ScrollStitcher.endOfPageStationaryFrames
        // A step that is under way can still move the page.
        guard showsNothingNew || endAnswers > 0, mode == .automatic, machine.autoStepOwner != id else {
            return .proceed
        }
        let epoch = machine.pauseEpoch
        let isAtEnd = await confirmsEnd(target)
        guard isCurrent(id), machine.pendingFinish == nil else { return .finished }
        guard state == .collecting, mode == .automatic, machine.pauseEpoch == epoch else { return .skipAutoStep }
        // The page can have moved to its end after this view was taken, and the view of the end can still
        // wait behind others. Only a view taken after that answer shows that nothing is missing. Wait for it
        // without a step: at the end of a page, a step scrolls what is around it.
        if isAtEnd == true {
            endAnswers = showsNothingNew ? endAnswers + 1 : 1
            guard endAnswers < ScrollStitcher.endOfPageStationaryFrames else {
                finishCollecting(partial: nil)
                return .finished
            }
        } else if isAtEnd == false, endAnswers > 0 {
            pageGrew()
            return .proceed
        } else {
            // Without an answer the one before still holds for a while: a busy app is no reason to scroll.
            unansweredSteps += 1
            guard endAnswers > 0, unansweredSteps < ScrollStitcher.endOfPageStationaryFrames else {
                finishCollecting(partial: .stoppedMoving)
                return .finished
            }
        }
        awaitView(target, id: id)
        return .skipAutoStep
    }

    /// It was at its end and is not any more: it can be scrolled again, and gets as many tries as before.
    private func pageGrew() {
        (unansweredSteps, endAnswers, stillViews) = (0, 0, 0)
    }

    /// Whether the target says that its page is at the end; nil when it does not say. A page that does not
    /// move can also be stalled or still loading, so without that answer the result is partial. So it is when
    /// the page was scrolled to its end during a pause: what is between was never joined.
    private func confirmsEnd(_ target: CaptureTarget) async -> Bool? {
        guard !missedView, settings.preferences.automaticScrollingEnabled, accessibility.isTrusted else { return false }
        return await autoScroller?.isAtEnd(target, direction: direction)
    }

    /// Starts a step outside the settle timer's task. A frame cancels that timer, and a step it
    /// canceled along with it would leave nothing to scroll the page again.
    private func startStep(_ target: CaptureTarget, id: UUID) {
        Task { [weak self] in await self?.autoStep(target, id: id) }
    }

    /// Sends one scroll step and, once it was sent, waits `automaticSettleInterval` for a frame.
    /// Runs from the collection loop or `startStep`; one step at a time, and none while a frame is being
    /// matched: the end of that match sends the next one, so the page never moves twice between two views.
    private func autoStep(_ target: CaptureTarget, id: UUID) async {
        guard isCurrent(id), state == .collecting, machine.pendingFinish == nil, mode == .automatic,
            machine.autoStepOwner != id, !machine.appendInFlight
        else { return }
        guard settings.preferences.automaticScrollingEnabled else {
            machine.fallbackToManual()
            autoScroller?.stop()
            return
        }
        guard accessibility.isTrusted, let autoScroller else {
            machine.fallbackToManual()
            notice = .accessibilityRevoked
            return
        }
        guard
            let epoch = machine.beginAutoStep(
                for: id, automaticScrollingEnabled: true, accessibilityTrusted: true)
        else { return }
        let step = await autoScroller.step(target, direction: direction)
        switch machine.completeAutoStep(
            for: id, startedEpoch: epoch,
            automaticScrollingEnabled: settings.preferences.automaticScrollingEnabled)
        {
        case .ignore:
            return
        case .disableAutomatic:
            autoScroller.stop()
            return
        case .rescheduleAfterPauseResume:
            // A Pause/Resume ran while the pre-pause step was unwinding: ignore its result
            // (stopping the scroller on Pause can report `.targetLost`) and take a fresh step.
            startStep(target, id: id)
            return
        case .applyOutcome:
            break
        }
        switch step {
        case .scrolled:
            // A frame that is still being matched answers this step, however long the match takes.
            guard !machine.appendInFlight else { return }
            awaitView(target, id: id)
        case .reachedEnd:
            finishCollecting(partial: nil)
        case .targetLost:
            targetLost()
        }
    }

    private func awaitView(_ target: CaptureTarget, id: UUID) {
        settleTask?.cancel()
        settleTask = Task { [weak self, clock] in
            do { try await clock.sleep(for: Self.automaticSettleInterval) } catch { return }
            await self?.settleElapsed(target, id: id)
        }
    }

    /// No frame answered the last scroll step: the page did not move. Runs in `settleTask`, which the
    /// next frame, Pause, Resume and every ending cancel.
    private func settleElapsed(_ target: CaptureTarget, id: UUID) async {
        guard isCurrent(id) else { return }
        unansweredSteps += 1
        // Nothing waited behind the last view, so one answer is enough here.
        guard unansweredSteps >= ScrollStitcher.endOfPageStationaryFrames || endAnswers > 0 else {
            startStep(target, id: id)
            return
        }
        let isAtEnd = await confirmsEnd(target)
        guard isCurrent(id) else { return }
        if isAtEnd == false, endAnswers > 0 {
            pageGrew()
            startStep(target, id: id)
            return
        }
        guard isAtEnd == true || unansweredSteps >= ScrollStitcher.endOfPageStationaryFrames else {
            // A busy app: ask again. A view or Pause that came meanwhile goes on by itself.
            if !Task.isCancelled { awaitView(target, id: id) }
            return
        }
        finishCollecting(partial: isAtEnd == true ? nil : .stoppedMoving)
    }

    /// The 2-minute limit, independent of frame arrival; paused time counts.
    private func deadlineReached(id: UUID) {
        guard machine.sessionID == id else { return }
        switch state {
        case .collecting:
            finishCollecting(partial: .limit(.duration), event: .limitReached(.duration))
        case .paused:
            finishCollecting(partial: .limit(.duration))
        default:
            break
        }
    }

    private func finishCollecting(partial: ScrollPartialReason?, event: ScrollEvent = .stop) {
        let resolvedPartial: ScrollPartialReason? =
            if case .limit = partial {
                partial
            } else if case .limit = rejectedAppendPartial {
                rejectedAppendPartial
            } else {
                partial ?? rejectedAppendPartial
            }
        switch machine.requestFinish(partial: resolvedPartial, event: event) {
        case .alreadyPending:
            return
        case .deferred(let shouldStopStream):
            // Keep the collection task: it settles the admitted append, then calls `completeFinish`.
            stopStream(shouldStopFrames: shouldStopStream)
            cancelTimers()
        case .immediate(let shouldStopStream):
            stopStream(shouldStopFrames: shouldStopStream)
            cancelTimers()
            completeFinish(partial: resolvedPartial, event: event)
        }
    }

    private func completeFinish(partial: ScrollPartialReason?, event: ScrollEvent) {
        task?.cancel()
        task = nil
        pageEndLikely = false
        partialReason = partial
        let count = stitcher.acceptedFrameCount
        guard machine.completeFinish(event: event, acceptedFrameCount: count) else {
            partialReason = nil
            stitcher.reset(direction: direction)
            diagnostics?.record(.scrollCaptureFailed(failure: .noFrames, frames: 0))
            return
        }
        acceptedFrames = count
        diagnostics?.record(
            .scrollCaptureFinished(
                frames: acceptedFrames, automatic: mode == .automatic, partial: partial != nil,
                duration: elapsedSinceStart()))
        outputSize = stitcher.outputSize
        guard let id = machine.sessionID else { return }
        task = Task { [weak self] in
            guard let self else { return }
            let image = await self.stitcher.preview(maxLength: Self.previewMaxLength)
            guard self.machine.sessionID == id, self.state == .reviewing else { return }
            // No preview means the stitch cannot be drawn within its budget: say so, rather than
            // leave the review waiting with Accept unavailable.
            guard let image else {
                _ = self.machine.markAssemblyFailed(for: id)
                self.notice = .assemblyFailed
                return
            }
            if self.machine.markPreviewReady(for: id) {
                self.preview = image
            }
        }
    }

    private func handle(_ error: CaptureError) {
        switch error {
        case .canceled:
            // Our own cancellation is filtered by isCurrent before this handler. A current
            // stream can also be stopped through macOS's screen-sharing controls.
            cancel()
        case .targetUnavailable, .system:
            targetLost()
        case .permissionDenied:
            fail(.permissionRevoked)
        case .displayChanged:
            fail(.displayChanged)
        }
    }

    private func fail(_ failure: ScrollFailure) {
        let framesCount = stitcher.acceptedFrameCount
        let (failed, shouldStopStream) = machine.interrupt(because: failure)
        guard failed else { return }
        diagnostics?.record(.scrollCaptureFailed(failure: DiagnosticScrollFailure(failure), frames: framesCount))
        tearDown(shouldStopStream: shouldStopStream)
    }

    // MARK: Bookkeeping

    private func tearDown(shouldStopStream: Bool) {
        cancelTimers()
        task?.cancel()
        task = nil
        stopStream(shouldStopFrames: shouldStopStream)
        stitcher.reset(direction: direction)
        resetProgress()
    }

    private func cancelTimers() {
        deadlineTask?.cancel()
        deadlineTask = nil
        settleTask?.cancel()
        settleTask = nil
        (unansweredSteps, endAnswers, stillViews) = (0, 0, nil)
    }

    private func stopStream(shouldStopFrames: Bool) {
        autoScroller?.stop()
        if shouldStopFrames {
            frames.stop()
        }
    }

    private func resetProgress() {
        machine.resetProgress()
        acceptedFrames = 0
        outputSize = PixelSize(width: 0, height: 0)
        seams = []
        partialReason = nil
        preview = nil
        pageEndLikely = false
        startedAt = nil
        rejectedAppendPartial = nil
        missedView = false
    }

    /// The stitch's length along the scroll direction.
    private var stitchedLength: Int {
        direction == .horizontal ? stitcher.outputSize.width : stitcher.outputSize.height
    }

    private func elapsedSinceStart() -> Duration {
        guard let startedAt else { return .zero }
        return max(.zero, clock.uptime() - startedAt)
    }

    private func isCurrent(_ id: UUID) -> Bool {
        machine.sessionID == id && !Task.isCancelled
    }
}
