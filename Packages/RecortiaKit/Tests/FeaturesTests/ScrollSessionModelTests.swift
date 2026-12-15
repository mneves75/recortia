import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform
import Testing

@testable import Features

// Failure modes (FR-10, SCR-02/04, PERM-02): screen permission missing; automatic mode requested
// without Accessibility (must stay manual and explain); ambiguous match (pause, never fabricate);
// a limit reached (review with a partial reason); target loss, display change, or permission
// revocation mid-stream (stop immediately); a late frame after Stop/Cancel (dropped); Stop with
// zero frames; assembly over budget; Accessibility revoked while scrolling automatically.
@MainActor
final class ScrollHarness {
    let frames = FakeFrameSource()
    let stitcher = FakeStitcher()
    let scroller = FakeAutoScroller()
    let accessibility: FakeAccessibilityPermission
    let permission: FakeScreenPermission
    let assets = FakeAssetService()
    let clock = ManualClock()
    let settings = SettingsStore(storage: MemoryPreferenceStorage())
    let model: ScrollSessionModel
    var accepted: [DocumentSession] = []
    var acceptedMasking: [Bool] = []
    let target = CaptureTarget.region(Rect(x: 0, y: 0, width: 400, height: 300), display: TestFixtures.primaryDisplay)

    init(trusted: Bool = false, automaticPreference: Bool = false, screenGranted: Bool = true) {
        accessibility = FakeAccessibilityPermission(isTrusted: trusted)
        permission = FakeScreenPermission(isGranted: screenGranted)
        settings.update { $0.automaticScrollingEnabled = automaticPreference }
        model = ScrollSessionModel(
            frames: frames, stitcher: stitcher, autoScroller: scroller, accessibility: accessibility,
            screenPermission: permission, assets: assets, clock: clock, settings: settings)
        model.onAccepted = { [unowned self] session, masks in
            self.accepted.append(session)
            self.acceptedMasking.append(masks)
        }
    }

    func startCollecting() async {
        _ = await model.begin()
        model.chooseTarget(target)
        model.start()
        await waitFor("collecting and waiting for a frame") {
            self.model.state == .collecting && self.frames.frames.waiterCount == 1
        }
    }
}

@Suite("ScrollSessionModel (FR-10, SCR-02/04)")
@MainActor
struct ScrollSessionModelTests {
    @Test("A canceled session's suspended automatic step cannot stall its replacement")
    func replacementDoesNotInheritStepInFlight() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.holdSteps = true
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("old automatic step") { h.scroller.pendingSteps.waiterCount == 1 }
        h.model.cancel()
        h.scroller.holdSteps = false
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("new session's first frame") { h.model.acceptedFrames == 1 }
        #expect(h.scroller.stepCount == 2)
        h.scroller.pendingSteps.resolve(())
        await waitFor("old step returned") { h.scroller.pendingSteps.waiterCount == 0 }
        #expect(h.model.state == .collecting)
        h.model.cancel()
    }

    @Test("Automatic mode requires both the preference and Accessibility trust")
    func automaticModeGate() async {
        let off = ScrollHarness(trusted: true, automaticPreference: false)
        _ = await off.model.begin()
        off.model.chooseTarget(off.target)
        #expect(off.model.mode == .manual)
        #expect(off.model.notice == nil)

        let untrusted = ScrollHarness(trusted: false, automaticPreference: true)
        _ = await untrusted.model.begin()
        untrusted.model.chooseTarget(untrusted.target)
        #expect(untrusted.model.mode == .manual)
        #expect(untrusted.model.notice == .automaticNeedsAccessibility)
        #expect(untrusted.accessibility.promptCount == 0)

        let on = ScrollHarness(trusted: true, automaticPreference: true)
        _ = await on.model.begin()
        on.model.chooseTarget(on.target)
        #expect(on.model.mode == .automatic)
    }

    @Test("Automatic mode scrolls after each frame and ends at the page end")
    func automaticScrolling() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.steps = [.scrolled, .reachedEnd]
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1") { h.model.acceptedFrames == 1 && h.frames.frames.waiterCount == 1 }
        h.frames.deliver()
        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.scroller.stepCount == 2)
        #expect(h.scroller.stopCount >= 1)
        #expect(h.model.partialReason == nil)
    }

    @Test("Target loss during automatic scrolling stops everything immediately")
    func automaticTargetLoss() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.steps = [.targetLost]
        await h.startCollecting()
        let resetsBefore = h.stitcher.resetCount
        h.frames.deliver()
        await waitFor("failed") { h.model.state == .failed(.targetLost) }
        #expect(h.frames.stopCount >= 1)
        #expect(h.scroller.stopCount >= 1)
        #expect(h.stitcher.resetCount > resetsBefore)
        #expect(h.model.acceptedFrames == 0)
    }

    @Test("Canceling before collection begins never starts a capture stream (security audit)")
    func cancelBeforeCollectStartsNoStream() async {
        let h = ScrollHarness(trusted: false, automaticPreference: false)
        #expect(await h.model.begin())
        h.model.chooseTarget(h.target)
        h.model.start()
        h.model.cancel()  // before the collect task first runs
        for _ in 0..<50 { await Task.yield() }
        #expect(h.frames.startCount == 0, "an orphaned stream would keep capturing with nothing consuming it")
    }

    // Failure mode (Codex review): session A is canceled while its stream is still starting and
    // session B starts; when A's start resumes, A's cleanup must not stop B's stream.
    @Test("A canceled session's late stream start never stops the next session's stream")
    func lateStartOfCanceledSessionSparesNextSession() async {
        let h = ScrollHarness(trusted: false, automaticPreference: false)
        h.frames.holdStarts = true
        #expect(await h.model.begin())
        h.model.chooseTarget(h.target)
        h.model.start()
        await waitFor("A starting") { h.frames.starts.waiterCount == 1 }
        h.model.cancel()
        #expect(await h.model.begin())
        h.model.chooseTarget(h.target)
        h.model.start()
        await waitFor("B starting") { h.frames.starts.waiterCount == 2 }
        let stopsBefore = h.frames.stopCount
        h.frames.starts.resolve(())  // A's start finishes after B took over the frame source
        for _ in 0..<50 { await Task.yield() }
        #expect(h.frames.stopCount == stopsBefore, "A stopped the stream B now owns")
        h.frames.starts.resolve(())
        await waitFor("B waiting for frames") { h.frames.frames.waiterCount == 1 }
        #expect(h.model.state == .collecting)
    }

    @Test("Revoked Accessibility falls back to manual mode instead of scrolling")
    func accessibilityRevokedFallsBackToManual() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        await h.startCollecting()
        h.accessibility.isTrusted = false
        h.frames.deliver()
        await waitFor("manual") { h.model.mode == .manual }
        #expect(h.scroller.stepCount == 0)
        #expect(h.model.notice == .accessibilityRevoked)
        #expect(h.model.state == .collecting)
    }

    @Test("An ambiguous match pauses and never appends; Stop then labels the result partial")
    func ambiguousPauses() async {
        let h = ScrollHarness()
        h.stitcher.script = [.accepted(offset: 0), .ambiguous(.ambiguousMatch)]
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1") { h.model.acceptedFrames == 1 && h.frames.frames.waiterCount == 1 }
        h.frames.deliver()
        await waitFor("paused") { h.model.state == .paused(.ambiguousMatch) }
        #expect(h.model.acceptedFrames == 1)

        h.model.stop()
        #expect(h.model.state == .reviewing)
        #expect(h.model.partialReason == .ambiguous(.ambiguousMatch))
        await waitFor("preview ready") { h.model.preview != nil }
        await h.model.accept()
        #expect(
            h.assets.registeredStitched.first?.origin
                == .scrollCapture(partialReason: .ambiguous(.ambiguousMatch), pointPixelScale: 1))
    }

    @Test("A reached limit ends collection into review with a partial reason (SCR-04)")
    func limitReached() async {
        let h = ScrollHarness()
        h.stitcher.script = [.accepted(offset: 0), .limitReached(.height)]
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1") { h.model.acceptedFrames == 1 && h.frames.frames.waiterCount == 1 }
        h.frames.deliver()
        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.model.partialReason == .limit(.height))
        #expect(h.frames.stopCount >= 1)
    }

    @Test("Paused during an in-flight limitReached append preserves pause without stopping the stream")
    func pausedDuringInFlightLimitReachedPreservesPausedStream() async {
        let h = ScrollHarness()
        h.stitcher.script = [.accepted(offset: 0), .limitReached(.height)]
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1 accepted") { h.model.acceptedFrames == 1 && h.frames.frames.waiterCount == 1 }

        h.stitcher.holdAppends = true
        h.frames.deliver()
        await waitFor("frame 2 append in flight") { h.stitcher.appends.waiterCount == 1 }
        h.model.pause()
        #expect(h.model.state == .paused(.userPaused))

        h.stitcher.appends.resolve(())
        await waitFor("append settled") { h.frames.frames.waiterCount == 1 || h.frames.stopCount > 0 }
        #expect(h.model.state == .paused(.userPaused))
        #expect(h.frames.stopCount == 0)

        h.model.stop()
        await waitFor("review settled") { h.model.state == .reviewing }
        #expect(h.model.acceptedFrames == 1)
        #expect(h.model.partialReason == .limit(.height))
    }

    @Test("Automatic end after resuming from a limitReached append during pause preserves limit partialReason")
    func automaticEndAfterPausedLimitReachedPreservesLimitReason() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.atEnd = true
        h.stitcher.script = [.accepted(offset: 0), .limitReached(.height)]
        await h.startCollecting()

        h.frames.deliver()
        await waitFor("frame 1 accepted and first step armed") {
            h.model.acceptedFrames == 1
                && ScrollSessionModelEndingTests.settleArmed(h, steps: 1)
                && h.frames.frames.waiterCount == 1
        }

        h.stitcher.holdAppends = true
        h.frames.deliver()
        await waitFor("frame 2 append in flight") { h.stitcher.appends.waiterCount == 1 }
        h.model.pause()
        #expect(h.model.state == .paused(.userPaused))

        h.stitcher.appends.resolve(())
        await waitFor("append settled while paused") { h.frames.frames.waiterCount == 1 || h.frames.stopCount > 0 }
        #expect(h.model.state == .paused(.userPaused))

        h.model.resume()
        await waitFor("resume step armed") { ScrollSessionModelEndingTests.settleArmed(h, steps: 2) }
        for retry in 1..<ScrollSessionModelEndingTests.endThreshold {
            h.clock.advance(bySeconds: ScrollSessionModelEndingTests.settleSeconds)
            await waitFor("retry step \(retry)") { ScrollSessionModelEndingTests.settleArmed(h, steps: 2 + retry) }
        }
        h.clock.advance(bySeconds: ScrollSessionModelEndingTests.settleSeconds)

        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.model.acceptedFrames == 1)
        #expect(h.model.partialReason == .limit(.height))
    }

    @Test(
        "Stream errors stop the session with a typed failure",
        arguments: [
            (CaptureError.targetUnavailable, ScrollFailure.targetLost),
            (.permissionDenied, .permissionRevoked),
            (.displayChanged, .displayChanged),
        ])
    func streamErrors(error: CaptureError, expected: ScrollFailure) async {
        let h = ScrollHarness()
        await h.startCollecting()
        h.frames.frames.resolve(.failure(error))
        await waitFor("failed") { h.model.state == .failed(expected) }
        #expect(h.frames.stopCount >= 1)
    }

    @Test("Denied screen permission keeps the session idle and explains")
    func screenPermissionDenied() async {
        let h = ScrollHarness(screenGranted: false)
        #expect(await h.model.begin() == false)
        #expect(h.model.state == .idle)
        #expect(h.model.notice == .screenPermissionDenied)
        #expect(h.frames.startCount == 0)
    }

    /// Stops after one accepted frame; the review is open, its preview not necessarily yet.
    private func review(_ h: ScrollHarness) async {
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1") { h.model.acceptedFrames == 1 }
        h.model.stop()
    }

    /// Starts an Accept that is held inside its assembly.
    private func acceptHeldInAssembly(_ h: ScrollHarness) async -> Task<Void, Never> {
        await waitFor("preview ready") { h.model.preview != nil }
        h.stitcher.holdFirstAssemble = true
        let accept = Task { await h.model.accept() }
        await waitFor("assembling") { h.stitcher.assembles.waiterCount == 1 }
        return accept
    }

    // Failure mode (review R3-D08): Return pressed while "Preparing preview" showed accepted a
    // capture nobody had reviewed.
    @Test("Accept is refused until the preview is shown")
    func acceptWaitsForThePreview() async {
        let h = ScrollHarness()
        h.stitcher.holdPreview = true
        await review(h)
        await waitFor("preview pending") { h.stitcher.previews.waiterCount == 1 }
        #expect(h.model.state == .reviewing && h.model.preview == nil)
        #expect(h.model.canAccept == false)
        await h.model.accept()
        #expect(h.stitcher.assembleCount == 0, "accepted before the preview was shown")
        h.stitcher.previews.resolve(())
        await waitFor("preview ready") { h.model.preview != nil }
        #expect(h.model.canAccept)
    }

    // Failure mode (review R2-D14): repeated presses each started a full-size assembly.
    @Test("A second Accept while the first assembles starts no assembly")
    func acceptIsAdmittedOnce() async {
        let h = ScrollHarness()
        await review(h)
        let first = await acceptHeldInAssembly(h)
        #expect(h.model.canAccept == false)
        await h.model.accept()
        #expect(h.stitcher.assembleCount == 1, "a second Accept started another assembly")
        h.stitcher.assembles.resolve(())
        await first.value
        #expect(h.accepted.count == 1)
        #expect(h.model.state == .accepted)
    }

    // Failure mode (cross-review): Discard confirmed while an Accept was assembling threw the
    // capture away and the Accept then opened nothing, or opened an editor behind the prompt.
    // Decision: an Accept in progress makes Discard unavailable until it settles.
    @Test("Discard is unavailable while an Accept assembles, and the Accept completes")
    func discardWaitsForAcceptInProgress() async {
        let h = ScrollHarness()
        await review(h)
        #expect(h.model.canDiscard)
        let accept = await acceptHeldInAssembly(h)
        #expect(h.model.canDiscard == false)
        h.model.discard()
        #expect(h.model.state == .reviewing, "Discard canceled an Accept in progress")
        h.stitcher.assembles.resolve(())
        await accept.value
        #expect(h.model.state == .accepted)
        #expect(h.accepted.count == 1)
    }

    @Test("A preview that cannot be made reports the assembly failure instead of waiting forever")
    func previewFailureReportsAssembly() async {
        let h = ScrollHarness()
        h.stitcher.previewFails = true
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1") { h.model.acceptedFrames == 1 }
        h.model.stop()
        await waitFor("failure reported") { h.model.notice == .assemblyFailed }
        #expect(h.model.canAccept == false)
        #expect(h.model.state == .reviewing)
    }

    @Test("An assembly failure keeps the review open so the user can discard")
    func assemblyFailure() async {
        let h = ScrollHarness()
        h.stitcher.assembleFails = true
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1") { h.model.acceptedFrames == 1 }
        h.model.stop()
        await waitFor("preview ready") { h.model.preview != nil }
        await h.model.accept()
        #expect(h.model.state == .reviewing)
        #expect(h.model.notice == .assemblyFailed)
        #expect(h.accepted.isEmpty)
        // One rule, in the model: a failed assembly is not retried; the person discards.
        #expect(h.model.canAccept == false)
        await h.model.accept()
        #expect(h.stitcher.assembleCount == 1, "a failed assembly was retried")
        #expect(h.model.canDiscard)
        h.model.discard()
        #expect(h.model.state == .canceled)
    }

    @Test("A Pause/Resume race while an automatic step is in flight does not spuriously report targetLost")
    func pauseResumeDuringInFlightAutoStepIgnoresStaleTargetLost() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.holdSteps = true
        h.scroller.steps = [.targetLost, .scrolled]
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("first step in flight") { h.scroller.pendingSteps.waiterCount == 1 }

        // Pause calls autoScroller.stop() (which can make the in-flight step return `.targetLost`),
        // and rapid Resume returns to `.collecting` before that step unwinds.
        h.model.pause()
        #expect(h.model.state == .paused(.userPaused))
        h.model.resume()
        #expect(h.model.state == .collecting)

        // Release the pre-pause step (returning `.targetLost`) and let the post-resume step run.
        h.scroller.holdSteps = false
        h.scroller.pendingSteps.resolve(())
        await waitFor("post-resume step started") { h.scroller.stepCount == 2 }
        #expect(h.model.state == .collecting)

        // Second Pause/Resume while a Resume-spawned `settleTask` owns the in-flight step:
        // `pause()` cancels `settleTask`, so unwinding sees `Task.isCancelled == true` and must still
        // ignore the stale `.targetLost` and schedule a fresh step instead of stalling.
        h.scroller.holdSteps = true
        h.scroller.steps = [.targetLost, .scrolled]
        h.model.pause()
        h.model.resume()
        await waitFor("resume-owned step in flight") { h.scroller.pendingSteps.waiterCount == 1 }
        h.model.pause()
        h.model.resume()
        h.scroller.holdSteps = false
        h.scroller.pendingSteps.resolve(())
        await waitFor("recovered step after cancelled settleTask") { h.scroller.stepCount == 4 }
        #expect(h.model.state == .collecting)
        h.model.cancel()
    }

    @Test("Turning off automatic scrolling mid-step falls back to manual instead of reporting targetLost")
    func revokingAutomaticScrollingMidStepFallsBackToManual() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.holdSteps = true
        h.scroller.steps = [.targetLost]
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("step in flight") { h.scroller.pendingSteps.waiterCount == 1 }

        h.settings.update { $0.automaticScrollingEnabled = false }
        h.scroller.holdSteps = false
        h.scroller.pendingSteps.resolve(())
        await waitFor("mode switched to manual") { h.model.mode == .manual }
        #expect(h.model.state == .collecting)
        h.model.cancel()
    }

    @Test("Calling discard() during active collection stops the frame producer and cancels the session")
    func discardDuringActiveCollectionStopsStream() async {
        let h = ScrollHarness()
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("frame 1") { h.model.acceptedFrames == 1 }
        #expect(h.model.state == .collecting)
        #expect(h.frames.stopCount == 0)

        h.model.discard()
        #expect(h.model.state == .canceled)
        #expect(h.frames.stopCount == 1)
    }

}
