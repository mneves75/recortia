import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform
import Testing

@testable import Features

// Failure modes (FR-10, SCR-01/04, PERM-02): the page ends but the session keeps waiting (static
// pages deliver no new frames, so a frame-driven check never fires); a manual reader pauses
// mid-page and must not be stopped for it; the 2-minute limit is only checked when a frame
// arrives, so a static page or a paused session outlives it; Stop/Cancel while `nextFrame()` is
// blocked leaves a timer running that later rewrites the result; an external interrupt (lock,
// display change, permission loss) leaves the stream, the scroller, or the stitch alive, or lets
// a late frame through.
@Suite("ScrollSessionModel endings and interrupts (FR-10, SCR-01/04, PERM-02)")
@MainActor
struct ScrollSessionModelEndingTests {
    static let maxSeconds = seconds(ScrollLimits.default.maxDuration)
    static let settleSeconds = seconds(ScrollSessionModel.automaticSettleInterval)
    static let endThreshold = ScrollStitcher.endOfPageStationaryFrames

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// Delivers `count` frames, waiting after each until the model asks for the next one.
    static func deliverFrames(_ h: ScrollHarness, _ count: Int, sourceLocation: SourceLocation = #_sourceLocation)
        async
    {
        for _ in 0..<count {
            let before = h.stitcher.appendCount
            h.frames.deliver()
            await waitFor("frame \(before + 1) processed", sourceLocation: sourceLocation) {
                h.stitcher.appendCount == before + 1 && h.frames.frames.waiterCount == 1
            }
        }
    }

    /// Each scroll step has registered its own settle sleep (after the deadline's), and only the
    /// deadline and the newest settle timer are still pending.
    static func settleArmed(_ h: ScrollHarness, steps: Int) -> Bool {
        h.scroller.stepCount == steps && h.clock.sleepRequests.count == 1 + steps && h.clock.pendingSleepCount == 2
    }

    // MARK: End of page

    // Failure mode (Codex review): stationary frames are also what a stalled, lazy-loading page
    // produces; without the target confirming its end the result must be partial.
    @Test("Stationary frames end automatic capture as partial unless the target confirms its end")
    func stationaryWithoutConfirmedEndIsPartial() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.stitcher.script = [.accepted(offset: 0), .accepted(offset: 40)] + Array(repeating: .stationary, count: 3)
        await h.startCollecting()
        await Self.deliverFrames(h, 4)
        h.frames.deliver()
        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.model.partialReason == .stoppedMoving)
    }

    // Failure mode (Codex review): Pause while a frame was being stitched ended the collection
    // loop for good; after Resume the stream ran but no frame was ever consumed again.
    @Test("Pausing while a frame is being stitched keeps collection alive after Resume")
    func pauseDuringAppendKeepsCollecting() async {
        let h = ScrollHarness()
        await h.startCollecting()
        h.stitcher.holdAppends = true
        h.frames.deliver()
        await waitFor("append in progress") { h.stitcher.appends.waiterCount == 1 }
        h.model.pause()
        h.stitcher.appends.resolve(())
        await waitFor("frame 1 counted") { h.model.acceptedFrames == 1 }
        h.stitcher.holdAppends = false
        h.model.resume()
        await waitFor("waiting for the next frame") { h.frames.frames.waiterCount == 1 }
        h.frames.deliver()
        await waitFor("frame 2 accepted") { h.model.acceptedFrames == 2 }
        #expect(h.model.state == .collecting)
    }

    // Failure mode (review r2): Stop froze the review's dimensions and seams while an admitted
    // append was still mutating the stitcher, so the preview and the assembled image included
    // rows that the review metadata and seam markers did not.
    @Test("Stop while a frame is being stitched settles it into one consistent review", .timeLimit(.minutes(1)))
    func stopDuringAppendKeepsReviewConsistent() async throws {
        let h = ScrollHarness()
        h.stitcher.fixedEndLength = 10
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        h.stitcher.holdAppends = true
        h.frames.deliver()
        await waitFor("append in progress") { h.stitcher.appends.waiterCount == 1 }

        h.model.stop()
        #expect(h.frames.stopCount >= 1, "the stream stops immediately")
        h.stitcher.appends.resolve(())
        await waitFor("review settled") { h.model.state == .reviewing && h.model.preview != nil }

        #expect(h.stitcher.acceptedFrameCount == 2)
        #expect(h.model.acceptedFrames == 2)
        #expect(h.model.outputSize == h.stitcher.outputSize)
        #expect(h.model.seams == [90], "the seam where the settled frame joined, above the fixed footer")
        let assembled = try await h.stitcher.assemble()
        #expect(assembled.height == h.model.outputSize.height)
        #expect(h.model.partialReason == nil)
    }

    // Failure mode (review R2-D06): Stop during an append that the matcher then rejected froze the
    // review as complete, although the rejected viewport is missing from it.
    @Test(
        "Stop while the last frame is rejected keeps the rejection as the partial reason",
        .timeLimit(.minutes(1)),
        arguments: [
            (ScrollAppendResult.ambiguous(.lowConfidence), ScrollPartialReason.ambiguous(.lowConfidence)),
            (.limitReached(.side), .limit(.side)),
        ])
    func stopDuringRejectedAppendIsPartial(result: ScrollAppendResult, expected: ScrollPartialReason) async {
        let h = ScrollHarness()
        h.stitcher.script = [.accepted(offset: 0), result]
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        h.stitcher.holdAppends = true
        h.frames.deliver()
        await waitFor("append in progress") { h.stitcher.appends.waiterCount == 1 }
        h.model.stop()
        h.stitcher.appends.resolve(())
        await waitFor("review settled") { h.model.state == .reviewing }
        #expect(h.model.partialReason == expected)
        #expect(h.model.acceptedFrames == 1)
    }

    // Failure mode (review R2-D16): the duration handed to the matcher was wall-clock time, so a
    // clock correction two minutes forward reached the duration limit at the next frame.
    @Test("A wall-clock correction does not count toward the capture's duration")
    func wallClockJumpIsNotElapsedTime() async {
        let h = ScrollHarness()
        await h.startCollecting()
        h.clock.jumpWallClock(bySeconds: Self.maxSeconds + 1)
        await Self.deliverFrames(h, 1)
        #expect(h.stitcher.lastElapsed == .zero)
        h.clock.advance(bySeconds: 2)
        await Self.deliverFrames(h, 1)
        #expect(h.stitcher.lastElapsed == .seconds(2))
        #expect(h.model.state == .collecting)
    }

    @Test("Cancel while a stopped session is settling its last frame leaves no review", .timeLimit(.minutes(1)))
    func cancelWhileSettlingStop() async {
        let h = ScrollHarness()
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        h.stitcher.holdAppends = true
        h.frames.deliver()
        await waitFor("append in progress") { h.stitcher.appends.waiterCount == 1 }

        h.model.stop()
        h.model.cancel()
        h.stitcher.appends.resolve(())
        await drain()
        #expect(h.model.state == .canceled)
        #expect(h.model.preview == nil)
        #expect(h.model.seams.isEmpty)
        #expect(h.model.acceptedFrames == 0)
    }

    @Test("Automatic mode ends a page that stops moving as a complete result")
    func automaticEndOfPageFromStationaryFrames() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.atEnd = true
        // The page counts as still after three views, and two more are newer than the target's first yes.
        h.stitcher.script = [.accepted(offset: 0), .accepted(offset: 40)] + Array(repeating: .stationary, count: 5)
        await h.startCollecting()
        await Self.deliverFrames(h, 6)
        h.frames.deliver()
        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.model.partialReason == nil)
        #expect(!h.model.isPartial)
        #expect(h.scroller.stepCount == 6)  // no scroll after the end was seen
        #expect(h.scroller.stopCount >= 1)
        #expect(h.frames.stopCount >= 1)

        await waitFor("preview ready") { h.model.preview != nil }
        await h.model.accept()
        #expect(h.model.state == .accepted)
        #expect(h.assets.registeredStitched.first?.origin == .scrollCapture(partialReason: nil, pointPixelScale: 1))
    }

    static func runUntilStepsGoUnanswered(_ h: ScrollHarness) async {
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("first step, settle timer armed") { Self.settleArmed(h, steps: 1) }
        for retry in 1..<Self.endThreshold {
            h.clock.advance(bySeconds: Self.settleSeconds)
            await waitFor("retry step \(retry)") { Self.settleArmed(h, steps: 1 + retry) }
        }
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("reviewing") { h.model.state == .reviewing }
    }

    // Failure mode (spec review): the capture stream sends no frame for unchanged content, so a
    // page that stalls (lazy loading) looks like a page that ended. Without the target
    // confirming it is at its end, the result must not be labeled complete (SPEC.md: a partial
    // result must never be labeled complete).
    @Test(
        "Steps that go unanswered end as partial unless the target confirms it is at its end",
        arguments: [nil] as [Bool?])
    func unconfirmedEndIsPartial(atEnd: Bool?) async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.atEnd = atEnd
        await Self.runUntilStepsGoUnanswered(h)
        #expect(h.model.partialReason == .stoppedMoving)
    }

    @Test("A frame that moves the page restarts the settle count")
    func movementResetsSettleCount() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        h.scroller.atEnd = true
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("first step") { Self.settleArmed(h, steps: 1) }
        for retry in 1..<Self.endThreshold {
            h.clock.advance(bySeconds: Self.settleSeconds)
            await waitFor("retry \(retry)") { Self.settleArmed(h, steps: 1 + retry) }
        }
        h.frames.deliver()  // the page moved after all
        let stepsAfterMove = Self.endThreshold + 1
        await waitFor("frame 2") { h.model.acceptedFrames == 2 && Self.settleArmed(h, steps: stepsAfterMove) }
        for retry in 1..<Self.endThreshold {
            h.clock.advance(bySeconds: Self.settleSeconds)
            await waitFor("second run, retry \(retry)") { Self.settleArmed(h, steps: stepsAfterMove + retry) }
            #expect(h.model.state == .collecting)
        }
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.model.partialReason == nil)
    }

    @Test("Manual mode only hints at the page end and never stops by itself")
    func manualEndOfPageHint() async {
        let h = ScrollHarness()
        h.stitcher.script = [.accepted(offset: 0)] + Array(repeating: .stationary, count: 3) + [.accepted(offset: 40)]
        await h.startCollecting()
        await Self.deliverFrames(h, 3)
        #expect(!h.model.pageEndLikely)
        await Self.deliverFrames(h, 1)
        #expect(h.model.pageEndLikely)
        #expect(h.model.state == .collecting)

        h.clock.advance(bySeconds: 30)
        await drain()
        #expect(h.model.state == .collecting)
        #expect(h.scroller.stepCount == 0)

        await Self.deliverFrames(h, 1)
        #expect(h.model.acceptedFrames == 2)
        #expect(!h.model.pageEndLikely)

        h.model.stop()
        #expect(h.model.state == .reviewing)
        #expect(h.model.partialReason == nil)
    }

    // MARK: Duration limit

    @Test("The 2-minute limit ends collection even when no frame arrives")
    func durationLimitWithoutFrames() async {
        let h = ScrollHarness()
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        await waitFor("deadline armed") { h.clock.pendingSleepCount == 1 }
        h.clock.advance(bySeconds: Self.maxSeconds - 1)
        await drain()
        #expect(h.model.state == .collecting)

        h.clock.advance(bySeconds: 1)
        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.model.partialReason == .limit(.duration))
        #expect(h.frames.stopCount >= 1)
        #expect(h.frames.frames.waiterCount == 0)
        #expect(h.frames.deliver() == false)
        await drain()
        #expect(h.stitcher.appendCount == 1)

        await h.model.accept()
        #expect(
            h.assets.registeredStitched.first?.origin
                == .scrollCapture(partialReason: .limit(.duration), pointPixelScale: 1))
    }

    @Test("Reaching the 2-minute limit with nothing captured fails clearly")
    func durationLimitWithNothingCaptured() async {
        let h = ScrollHarness()
        await h.startCollecting()
        await waitFor("deadline armed") { h.clock.pendingSleepCount == 1 }
        h.clock.advance(bySeconds: Self.maxSeconds)
        await waitFor("failed") { h.model.state == .failed(.noFrames) }
        #expect(h.frames.stopCount >= 1)
        #expect(h.frames.frames.waiterCount == 0)
    }

    @Test("Paused time counts toward the 2-minute limit")
    func durationLimitWhilePaused() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        h.model.pause()
        #expect(h.model.state == .paused(.userPaused))
        h.clock.advance(bySeconds: Self.maxSeconds)
        await waitFor("reviewing") { h.model.state == .reviewing }
        #expect(h.model.partialReason == .limit(.duration))
        #expect(h.frames.stopCount >= 1)
        #expect(h.scroller.stopCount >= 1)
        #expect(h.frames.deliver() == false)
    }

    // MARK: Responsiveness

    @Test("Stop is immediate while a frame is awaited and releases every timer")
    func stopWhileBlocked() async {
        let h = ScrollHarness()
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        await waitFor("deadline armed") {
            h.clock.sleepRequests.contains(ScrollLimits.default.maxDuration) && h.clock.pendingSleepCount == 1
        }
        h.model.stop()
        #expect(h.model.state == .reviewing)
        #expect(h.frames.frames.waiterCount == 0)
        await waitFor("timers released") { h.clock.pendingSleepCount == 0 }

        h.clock.advance(bySeconds: Self.maxSeconds * 2)
        await drain()
        #expect(h.model.state == .reviewing)
        #expect(h.model.partialReason == nil)
        #expect(h.frames.deliver() == false)
        #expect(h.stitcher.appendCount == 1)
    }

    // MARK: Interrupts

    // The system screen-sharing Stop action also reports .canceled. Treating it as our
    // already-completed cancellation leaves the settle timer posting scroll events.
    @Test("System capture cancellation stops scrolling and releases pending timers")
    func systemCaptureCancellation() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        await waitFor("deadline and settle armed") { Self.settleArmed(h, steps: 1) }
        let resetsBefore = h.stitcher.resetCount
        #expect(h.frames.frames.resolve(.failure(.canceled)))
        await drain()
        #expect(h.model.state == .canceled)
        #expect(h.frames.stopCount >= 1)
        #expect(h.scroller.stopCount >= 1)
        #expect(h.stitcher.resetCount > resetsBefore)
        #expect(h.model.acceptedFrames == 0)
        #expect(h.model.preview == nil)
        #expect(h.clock.pendingSleepCount == 0)
        h.clock.advance(bySeconds: Self.settleSeconds)
        await drain()
        #expect(h.scroller.stepCount == 1)
        #expect(h.accepted.isEmpty)
    }

    @Test("System capture cancellation during stream startup ends the session")
    func systemCancellationDuringStartup() async {
        let h = ScrollHarness()
        h.frames.startError = .canceled
        _ = await h.model.begin()
        h.model.chooseTarget(h.target)
        h.model.start()
        await drain()
        #expect(h.model.state == .canceled)
        #expect(h.frames.stopCount >= 1)
        #expect(h.clock.pendingSleepCount == 0)
    }

    @Test(
        "An interrupt stops an active session at once and discards the stitch",
        arguments: [ScrollFailure.screenLocked])
    func interruptWhileCollecting(failure: ScrollFailure) async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        let resetsBefore = h.stitcher.resetCount
        h.model.interrupt(because: failure)
        #expect(h.model.state == .failed(failure))
        #expect(h.frames.stopCount >= 1)
        #expect(h.frames.frames.waiterCount == 0)
        #expect(h.scroller.stopCount >= 1)
        #expect(h.stitcher.resetCount > resetsBefore)
        #expect(h.model.acceptedFrames == 0)
        #expect(h.model.preview == nil)
        #expect(h.frames.deliver() == false)
        await waitFor("timers released") { h.clock.pendingSleepCount == 0 }
        h.clock.advance(bySeconds: Self.maxSeconds * 2)
        await drain()
        #expect(h.model.state == .failed(failure))
        #expect(h.stitcher.appendCount == 1)
        #expect(h.scroller.stepCount == 1)
        #expect(h.accepted.isEmpty)
    }

    @Test("An interrupt also ends a paused, armed, or selecting session")
    func interruptOtherActiveStates() async {
        let paused = ScrollHarness()
        await paused.startCollecting()
        await Self.deliverFrames(paused, 1)
        paused.model.pause()
        paused.model.interrupt(because: .displayChanged)
        #expect(paused.model.state == .failed(.displayChanged))
        #expect(paused.frames.stopCount >= 1)

        let armed = ScrollHarness()
        _ = await armed.model.begin()
        armed.model.chooseTarget(armed.target)
        armed.model.interrupt(because: .screenLocked)
        #expect(armed.model.state == .failed(.screenLocked))
        armed.model.start()
        #expect(armed.frames.startCount == 0)

        let selecting = ScrollHarness()
        _ = await selecting.model.begin()
        selecting.model.interrupt(because: .permissionRevoked)
        #expect(selecting.model.state == .failed(.permissionRevoked))
        #expect(selecting.frames.startCount == 0)
    }

    @Test("An interrupt leaves a finished review and an idle model alone")
    func interruptOutsideCapture() async {
        let idle = ScrollHarness()
        idle.model.interrupt(because: .screenLocked)
        #expect(idle.model.state == .idle)

        let h = ScrollHarness()
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        h.model.stop()
        #expect(h.model.state == .reviewing)
        h.model.interrupt(because: .screenLocked)
        #expect(h.model.state == .reviewing)
        await waitFor("preview ready") { h.model.preview != nil }
        await h.model.accept()
        #expect(h.model.state == .accepted)
        #expect(h.accepted.count == 1)
    }
    @Test("Resume cannot restart automatic scrolling while Stop settles an append")
    func resumeDuringPendingFinishDoesNotScroll() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        let steps = h.scroller.stepCount
        #expect(steps == 1)
        h.stitcher.holdAppends = true
        #expect(h.frames.deliver())
        await waitFor("append suspended") { h.stitcher.appends.waiterCount == 1 }
        h.model.pause()
        h.model.stop()
        h.model.resume()
        await drain()
        #expect(h.model.state == .paused(.userPaused))
        #expect(h.scroller.stepCount == steps)
        h.clock.advance(bySeconds: Self.settleSeconds)
        await drain()
        #expect(h.scroller.stepCount == steps)
        #expect(h.stitcher.appends.resolve(()))
        await waitFor("review settled") { h.model.state == .reviewing && h.model.preview != nil }
        h.model.resume()
        h.clock.advance(bySeconds: Self.settleSeconds)
        await drain()
        #expect(h.scroller.stepCount == steps)
        #expect(h.frames.startCount == 1)
        #expect(!h.frames.deliver())
        #expect(h.model.acceptedFrames == 2)
        #expect(h.accepted.isEmpty && h.assets.registeredStitched.isEmpty)
    }

    @Test("A step returning after Stop cannot arm a timer or scroll while an append settles")
    func pendingFinishWhileScrollerSuspendedDoesNotScroll() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        await waitFor("settle timer armed") { Self.settleArmed(h, steps: 1) }
        h.scroller.holdSteps = true
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("the timer's step suspended") { h.scroller.pendingSteps.waiterCount == 1 }
        h.stitcher.holdAppends = true
        #expect(h.frames.deliver())
        await waitFor("append suspended") { h.stitcher.appends.waiterCount == 1 }
        let steps = h.scroller.stepCount
        #expect(steps == 2)
        h.model.stop()
        h.scroller.holdSteps = false
        #expect(h.scroller.pendingSteps.resolve(()))
        await drain()
        #expect(h.clock.pendingSleepCount == 0)
        #expect(h.scroller.stepCount == steps)
        h.clock.advance(bySeconds: Self.settleSeconds)
        await drain()
        #expect(h.scroller.stepCount == steps)
        #expect(h.stitcher.appends.resolve(()))
        await waitFor("review settled") { h.model.state == .reviewing && h.model.preview != nil }
        h.model.resume()
        h.clock.advance(bySeconds: Self.settleSeconds)
        await drain()
        #expect(h.scroller.stepCount == steps)
        #expect(h.clock.pendingSleepCount == 0)
        #expect(h.frames.startCount == 1)
        #expect(!h.frames.deliver())
        #expect(h.accepted.isEmpty && h.assets.registeredStitched.isEmpty)
    }

    // Failure mode (H1): settleElapsed suspended inside `autoScroller.isAtEnd`, a new frame arrived
    // and canceled `settleTask`, and the returning `isAtEnd` checked only `sessionID` and `state`
    // without `!Task.isCancelled`, aborting an active scroll.
    @Test("A canceled settle check returning after a new frame never aborts active collection")
    func canceledSettleEndQueryDoesNotAbortActiveScroll() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        h.scroller.atEnd = true
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("first step armed") { Self.settleArmed(h, steps: 1) }
        for retry in 1..<Self.endThreshold {
            h.clock.advance(bySeconds: Self.settleSeconds)
            await waitFor("retry step \(retry)") { Self.settleArmed(h, steps: 1 + retry) }
        }
        h.scroller.holdEndQueries = true
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("isAtEnd suspended") { h.scroller.pendingEndQueries.waiterCount == 1 }

        // A real frame arrives before isAtEnd answers, proving the page moved and cancelling settleTask.
        #expect(h.frames.deliver())
        await waitFor("frame 2 accepted") { h.model.acceptedFrames == 2 }
        #expect(h.scroller.pendingEndQueries.resolve(()))
        await drain()

        #expect(h.model.state == .collecting)
        #expect(h.model.acceptedFrames == 2)
        #expect(h.model.partialReason == nil)
        #expect(h.frames.stopCount == 0)
    }

    @Test("Monotonic deadline fires immediately when clock stalled past maxDuration before deadlineTask ran")
    func deadlineEnforcesMonotonicUptime() async {
        let h = ScrollHarness()
        _ = await h.model.begin()
        h.model.chooseTarget(h.target)
        h.model.start()
        // Stall monotonic uptime past maxDuration before yielding to deadlineTask.
        h.clock.stall(bySeconds: Self.maxSeconds)
        await waitFor("deadline ended empty session") { h.model.state == .failed(.noFrames) }
        #expect(h.clock.sleepRequests.isEmpty, "deadlineTask must not sleep another full maxDuration")
    }

    // Failure mode (review P1): pausing while collect() awaits autoScroller.isAtEnd exited the
    // collection loop permanently, so resuming left the stream open without reading frames.
    @Test("Pausing while collect checks isAtEnd keeps the collection loop alive after Resume")
    func pauseDuringCollectEndQueryKeepsCollectionLoopAlive() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        h.stitcher.script =
            [.accepted(offset: 0), .accepted(offset: 40)]
            + Array(repeating: .stationary, count: Self.endThreshold)
            + [.accepted(offset: 80)]
        h.scroller.atEnd = true
        await h.startCollecting()
        await Self.deliverFrames(h, 2 + Self.endThreshold - 1)

        h.scroller.holdEndQueries = true
        #expect(h.frames.deliver())
        await waitFor("collect isAtEnd suspended") { h.scroller.pendingEndQueries.waiterCount == 1 }

        h.model.pause()
        #expect(h.model.state == .paused(.userPaused))
        #expect(h.scroller.pendingEndQueries.resolve(()))
        await drain()
        #expect(h.model.state == .paused(.userPaused))

        h.model.resume()
        await waitFor("collection loop still awaits next frame") { h.frames.frames.waiterCount == 1 }
        #expect(h.frames.deliver())
        await waitFor("frame 3 accepted after resume") { h.model.acceptedFrames == 3 }
        #expect(h.model.state == .collecting)
        #expect(h.frames.stopCount == 0)
    }

    // Failure mode (review P1): pausing and resuming while collect() awaits autoScroller.isAtEnd
    // left state == .collecting when the stale atEnd == true returned, prematurely ending capture.
    @Test("Pausing and resuming while collect checks isAtEnd discards the stale end result")
    func pauseAndResumeDuringCollectEndQueryDiscardsStaleAtEnd() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        h.stitcher.script =
            [.accepted(offset: 0), .accepted(offset: 40)]
            + Array(repeating: .stationary, count: Self.endThreshold)
            + [.accepted(offset: 80)]
        h.scroller.atEnd = true
        await h.startCollecting()
        await Self.deliverFrames(h, 2 + Self.endThreshold - 1)

        h.scroller.holdEndQueries = true
        #expect(h.frames.deliver())
        await waitFor("collect isAtEnd suspended") { h.scroller.pendingEndQueries.waiterCount == 1 }

        h.model.pause()
        h.model.resume()
        #expect(h.model.state == .collecting)
        #expect(h.scroller.pendingEndQueries.resolve(()))
        await drain()

        #expect(h.model.state == .collecting)
        #expect(h.frames.stopCount == 0)
        await waitFor("collection loop still awaits next frame") { h.frames.frames.waiterCount == 1 }
        #expect(h.frames.deliver())
        await waitFor("frame 3 accepted") { h.model.acceptedFrames == 3 }
    }

    @Test("cancelForSleep cancels active collection and preserves reviewing (SEC-07)")
    func cancelForSleepBehavior() async {
        let active = ScrollHarness(trusted: true, automaticPreference: true)
        await active.startCollecting()
        active.model.cancelForSleep()
        #expect(active.model.state == .canceled)
        #expect(active.frames.stopCount >= 1)
        #expect(active.scroller.stopCount >= 1)

        let reviewing = ScrollHarness()
        await reviewing.startCollecting()
        await Self.deliverFrames(reviewing, 1)
        reviewing.model.stop()
        #expect(reviewing.model.state == .reviewing)
        reviewing.model.cancelForSleep()
        #expect(reviewing.model.state == .reviewing)
        reviewing.model.cancel()
    }

    @Test("pause stops autoScroller and turning off automaticScrollingEnabled stops stepping (SEC-12)")
    func pauseAndPreferenceOffStopAutoScroll() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        let stopsBeforePause = h.scroller.stopCount
        h.model.pause()
        #expect(h.scroller.stopCount == stopsBeforePause + 1)

        h.model.resume()
        await waitFor("resumed automatic step and settle timer armed") {
            h.scroller.stepCount >= 2 && h.clock.pendingSleepCount == 2
        }
        let stepsBeforeToggle = h.scroller.stepCount
        let stopsBeforeToggle = h.scroller.stopCount
        h.settings.update { $0.automaticScrollingEnabled = false }
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("switched to manual") { h.model.mode == .manual }
        #expect(h.scroller.stepCount == stepsBeforeToggle)
        #expect(h.scroller.stopCount >= stopsBeforeToggle + 1)
    }

    @Test("Pausing and resuming while settleElapsed checks isAtEnd discards stale end result (SEC-12)")
    func pauseAndResumeDuringSettleEndQueryDiscardsStaleAtEnd() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        h.scroller.atEnd = true
        await h.startCollecting()
        h.frames.deliver()
        await waitFor("first step, settle timer armed") { Self.settleArmed(h, steps: 1) }
        for retry in 1..<Self.endThreshold {
            h.clock.advance(bySeconds: Self.settleSeconds)
            await waitFor("retry step \(retry)") { Self.settleArmed(h, steps: 1 + retry) }
        }
        h.scroller.holdEndQueries = true
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("settleElapsed isAtEnd suspended") { h.scroller.pendingEndQueries.waiterCount == 1 }

        h.model.pause()
        h.model.resume()
        #expect(h.model.state == .collecting)
        #expect(h.scroller.pendingEndQueries.resolve(()))
        await drain()
        #expect(h.model.state == .collecting)
        #expect(h.frames.stopCount == 0)
    }

    // MARK: Races found by the 2026-12 state machine audit

    // Failure mode: a step started by Resume or by the settle timer shared that timer's task. A
    // frame landing before the step returned canceled both, the step's result was dropped, and
    // nothing was left to scroll the page again.
    @Test("A frame landing during a step does not stop automatic scrolling", arguments: [true, false])
    func frameDuringStepKeepsScrolling(startedByResume: Bool) async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        await waitFor("first step armed") { Self.settleArmed(h, steps: 1) }
        h.scroller.holdSteps = true
        if startedByResume {
            h.model.pause()
            h.model.resume()
        } else {
            h.clock.advance(bySeconds: Self.settleSeconds)
        }
        await waitFor("second step in flight") { h.scroller.pendingSteps.waiterCount == 1 }
        await Self.deliverFrames(h, 1)
        h.scroller.holdSteps = false
        h.scroller.pendingSteps.resolve(())
        await waitFor("second step waits for a frame") { Self.settleArmed(h, steps: 2) }
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("third step") { h.scroller.stepCount == 3 }
        #expect(h.model.state == .collecting)
    }

    // Failure mode (found by exploring the model against ScrollSession.tla): a step answered while
    // the frame before it was still being matched started the settle timer. A match slower than the
    // timer then scrolled the page on, and ended the capture as "stopped moving" although the frame
    // showed new content.
    @Test("A slow match neither scrolls again nor counts as a page that stopped moving")
    func slowMatchIsNotAStoppedPage() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        await h.startCollecting()
        await Self.deliverFrames(h, 1)
        await waitFor("first step armed") { Self.settleArmed(h, steps: 1) }
        h.scroller.holdSteps = true
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("second step in flight") { h.scroller.pendingSteps.waiterCount == 1 }
        h.stitcher.holdAppends = true
        h.frames.deliver()
        await waitFor("match in progress") { h.stitcher.appends.waiterCount == 1 }
        h.scroller.holdSteps = false
        h.scroller.pendingSteps.resolve(())
        for _ in 0...Self.endThreshold {
            await drain()
            h.clock.advance(bySeconds: Self.settleSeconds)
        }
        await drain()
        #expect(h.scroller.stepCount == 2)

        h.stitcher.holdAppends = false
        h.stitcher.appends.resolve(())
        await waitFor("match counted") { h.model.acceptedFrames == 2 }
        await waitFor("third step") { h.scroller.stepCount == 3 }
        #expect(h.model.state == .collecting)
    }

    // Failure mode (found the same way): the third still frame arrived while the settle timer's step
    // was under way. The model asked at once whether the page had ended, and the answer ended the
    // capture although that step moved the page.
    @Test("A still page does not end the capture while a scroll step is under way")
    func stillFrameDuringStepDoesNotEnd() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        let still = Self.endThreshold
        h.stitcher.script = [.accepted(offset: 0)] + Array(repeating: .stationary, count: still)
        await h.startCollecting()
        await Self.deliverFrames(h, still)
        await waitFor("steps armed") { Self.settleArmed(h, steps: still) }
        h.scroller.holdSteps = true
        h.clock.advance(bySeconds: Self.settleSeconds)
        await waitFor("step in flight") { h.scroller.pendingSteps.waiterCount == 1 }
        await Self.deliverFrames(h, 1)
        #expect(h.scroller.endQueryDirections.isEmpty)

        h.scroller.holdSteps = false
        h.scroller.pendingSteps.resolve(())
        await Self.deliverFrames(h, 1)
        #expect(h.model.acceptedFrames == 2)
        #expect(h.model.state == .collecting)
    }

    // Failure mode: Resume scrolled before the stream was open. The real scroller has no window to
    // scroll yet and answers `.targetLost`, which ended the session.
    @Test("Pause and Resume while the stream opens neither scroll nor end the session")
    func resumeBeforeFirstFrameDoesNotScroll() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        h.frames.holdStarts = true
        h.scroller.steps = [.targetLost]
        _ = await h.model.begin()
        h.model.chooseTarget(h.target)
        h.model.start()
        await waitFor("stream opening") { h.frames.starts.waiterCount == 1 }
        h.model.pause()
        h.model.resume()
        await drain()
        #expect(h.scroller.stepCount == 0)
        #expect(h.model.state == .collecting)

        h.scroller.steps = []
        h.frames.starts.resolve(())
        await waitFor("stream open") { h.frames.frames.waiterCount == 1 }
        await Self.deliverFrames(h, 1)
        #expect(h.model.acceptedFrames == 1)
        #expect(h.scroller.stepCount == 1)
    }

    // Failure mode: the first frame was dropped while paused, so Resume scrolled the page past a
    // first view that no frame had captured.
    @Test("The first view is kept when it arrives while paused")
    func firstFrameIsKeptWhilePaused() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        await h.startCollecting()
        h.model.pause()
        await Self.deliverFrames(h, 1)
        #expect(h.model.acceptedFrames == 1)
        #expect(h.scroller.stepCount == 0)
        h.frames.deliver()
        await waitFor("later frame dropped") { h.frames.frames.waiterCount == 1 }
        #expect(h.stitcher.appendCount == 1)
        h.model.resume()
        await waitFor("scrolling again") { h.scroller.stepCount == 1 }
    }

    // Failure mode (found by ScrollSession.tla): nothing scrolls before a first view, so after
    // Resume a static page never sent another frame and the capture waited out its time limit.
    @Test("A first view over a limit ends the capture, even while paused")
    func firstViewOverLimitWhilePausedEnds() async {
        let h = ScrollHarness(trusted: true, automaticPreference: true)
        defer { h.model.cancel() }
        h.stitcher.script = [.limitReached(.memory)]
        await h.startCollecting()
        h.model.pause()
        h.frames.deliver()
        await waitFor("ended") { h.model.state == .failed(.noFrames) }
        #expect(h.frames.stopCount == 1)
        await waitFor("timers released") { h.clock.pendingSleepCount == 0 }
    }

    // Failure mode: a lock or sleep between the command and `begin`, or during the permission
    // prompt, found no session to stop, and the selection then opened on a locked Mac.
    @Test("A start canceled before it runs, or during the permission prompt, begins nothing", arguments: [true, false])
    func canceledStartBeginsNothing(screenGranted: Bool) async {
        let h = ScrollHarness(screenGranted: screenGranted)
        let request = Pending<Bool>()
        h.permission.pendingRequest = request
        let start = Task { await h.model.begin() }
        if !screenGranted { await waitFor("permission asked") { request.waiterCount == 1 } }
        start.cancel()
        request.resolve(true)
        #expect(await start.value == false)
        #expect(h.model.state == .idle)
    }
}
