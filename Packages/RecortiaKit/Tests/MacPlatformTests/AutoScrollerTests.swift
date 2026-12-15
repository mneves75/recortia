import CoreGraphics
import Domain
import Foundation
import Testing

@testable import MacPlatform

private let targetPID: pid_t = 777
private let display = TestSupport.display(id: 1, x: 0, y: 0, width: 1440, height: 900, scale: 2)
private let target = WindowInfo(
    id: 42, ownerName: "Browser", ownerPID: targetPID, title: nil, frame: Rect(x: 100, y: 100, width: 800, height: 600),
    displayID: 1)

private func observation(
    frontmost: pid_t? = targetPID, onScreen: Bool = true, fingerprint: String? = display.fingerprint,
    trusted: Bool = true
) -> AutoScrollObservation {
    AutoScrollObservation(
        frontmostPID: frontmost, targetWindowOnScreen: onScreen, displayFingerprint: fingerprint,
        accessibilityTrusted: trusted)
}

@MainActor
final class FakeScrollEnvironment: AutoScrollEnvironment {
    var current: AutoScrollObservation
    var observedWindowIDs: [CGWindowID] = []

    init(_ observation: AutoScrollObservation) { current = observation }

    func observe(windowID: CGWindowID, displayID: CGDirectDisplayID) -> AutoScrollObservation {
        observedWindowIDs.append(windowID)
        return current
    }
}

@MainActor
final class FakeScrollPoster: ScrollEventPosting {
    struct Post: Equatable {
        var vertical: Int32
        var horizontal: Int32 = 0
        var location: CGPoint
        var pid: pid_t
    }

    var posts: [Post] = []
    var succeeds = true

    func postScroll(vertical: Int32, horizontal: Int32, at location: CGPoint, toProcess pid: pid_t) -> Bool {
        posts.append(Post(vertical: vertical, horizontal: horizontal, location: location, pid: pid))
        return succeeds
    }
}

@Suite("Automatic scrolling stop policy (FR-10, SCR-03)")
struct AutoScrollStopPolicyTests {
    let policy = AutoScrollStopPolicy(
        targetPID: targetPID, controllerPID: ProcessInfo.processInfo.processIdentifier,
        displayFingerprint: display.fingerprint)

}

@MainActor
@Suite("Automatic scroller: targeted scroll events only while the policy allows (FR-10, PERM-01)")
struct AutoScrollerTests {
    @Test("Live target validation rejects moved, replaced, malformed, and covered windows")
    func targetIdentityBeforeEvents() {
        func entry(id: UInt32 = 42, pid: pid_t = targetPID, x: Double = 100) -> [String: Any] {
            [
                kCGWindowNumber as String: NSNumber(value: id), kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowIsOnscreen as String: true, kCGWindowLayer as String: 0,
                kCGWindowBounds as String: ["X": x, "Y": 100.0, "Width": 800.0, "Height": 600.0],
            ]
        }
        let point = CGPoint(x: 500, y: 400)
        #expect(LiveAutoScrollEnvironment.targetIsCurrent(target, at: point, in: [entry()]))
        for list in [
            [entry(x: 101)], [entry(pid: 778)], [[kCGWindowNumber as String: 42]],
            [entry(id: 43), entry()], [],
        ] {
            #expect(!LiveAutoScrollEnvironment.targetIsCurrent(target, at: point, in: list))
        }
        // The controller's HUD is excluded; other windows of the target app are not.
        #expect(
            LiveAutoScrollEnvironment.targetIsCurrent(
                target, at: point,
                in: [
                    entry(id: 99, pid: ProcessInfo.processInfo.processIdentifier), entry(),
                ]))
        // Fail closed when a window ahead of the target lacks an owner PID or valid geometry.
        let malformedBounds: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 7),
            kCGWindowOwnerPID as String: NSNumber(value: targetPID + 1),
            kCGWindowBounds as String: "not-a-rect",
        ]
        #expect(
            !LiveAutoScrollEnvironment.targetIsCurrent(
                target, at: point,
                in: [
                    [kCGWindowNumber as String: 42], entry(),
                ]))
        #expect(
            !LiveAutoScrollEnvironment.targetIsCurrent(
                target, at: point,
                in: [
                    malformedBounds, entry(),
                ]))
    }

    private func make(_ observation: AutoScrollObservation = observation()) throws -> (
        AutoScroller, FakeScrollEnvironment, FakeScrollPoster
    ) {
        let environment = FakeScrollEnvironment(observation)
        let poster = FakeScrollPoster()
        let scroller = try AutoScroller(
            target: target, display: display, scrollPoint: Point(x: 500, y: 400), environment: environment,
            poster: poster)
        return (scroller, environment, poster)
    }

    @Test("Starting without Accessibility fails and posts nothing")
    func requiresAccessibility() throws {
        let (scroller, _, poster) = try make(observation(trusted: false))
        #expect(throws: AutoScrollError.accessibilityNotTrusted) { try scroller.start() }
        #expect(scroller.scroll(byPixels: 40, direction: .vertical) == .notRunning)
        #expect(poster.posts.isEmpty)
    }

    @Test("A scroll point outside the target window is rejected")
    func scrollPointMustBeInsideTarget() {
        #expect(throws: AutoScrollError.targetUnavailable) {
            _ = try AutoScroller(
                target: target, display: display, scrollPoint: Point(x: 50, y: 50),
                environment: FakeScrollEnvironment(observation()), poster: FakeScrollPoster())
        }
    }

    @Test("Scrolling posts one pixel scroll-wheel event to the target process at the scroll point")
    func postsTargetedEvent() throws {
        let (scroller, environment, poster) = try make()
        try scroller.start()
        #expect(scroller.scroll(byPixels: 40, direction: .vertical) == .scrolled)
        #expect(
            poster.posts == [FakeScrollPoster.Post(vertical: -40, location: CGPoint(x: 500, y: 400), pid: targetPID)])
        #expect(environment.observedWindowIDs.allSatisfy { $0 == 42 })
    }

    @Test("A horizontal session posts its step on the horizontal axis only, revealing content to the right")
    func horizontalStep() throws {
        let (scroller, _, poster) = try make()
        try scroller.start()
        #expect(scroller.scroll(byPixels: 40, direction: .horizontal) == .scrolled)
        #expect(
            poster.posts == [
                FakeScrollPoster.Post(vertical: 0, horizontal: -40, location: CGPoint(x: 500, y: 400), pid: targetPID)
            ])
    }

    @Test("A frontmost-app change stops before the next event and stays stopped")
    func frontmostChangeLatches() throws {
        let (scroller, environment, poster) = try make()
        try scroller.start()
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .scrolled)
        environment.current = observation(frontmost: 1)
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .stopped(.frontmostAppChanged))
        environment.current = observation()
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .stopped(.frontmostAppChanged))
        #expect(poster.posts.count == 1)
        #expect(scroller.state == .stopped(.frontmostAppChanged))
    }

    @Test(
        "Target disappearance, display change, and revoked Accessibility each stop scrolling",
        arguments: [
            (observation(onScreen: false), AutoScrollStopReason.targetWindowGone),
            (observation(fingerprint: "rotated"), .displayChanged),
            (observation(trusted: false), .accessibilityRevoked),
        ])
    func environmentChangesStop(changed: AutoScrollObservation, expected: AutoScrollStopReason) throws {
        let (scroller, environment, poster) = try make()
        try scroller.start()
        environment.current = changed
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .stopped(expected))
        #expect(poster.posts.isEmpty)
    }

    @Test("A chosen window in a background app cannot receive automatic scroll events")
    func frontmostMustOwnTargetAtStart() throws {
        let (scroller, _, poster) = try make(observation(frontmost: 555))
        #expect(throws: AutoScrollError.targetUnavailable) { try scroller.start() }
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .notRunning)
        #expect(poster.posts.isEmpty)
    }

    @Test("The scrolling HUD may have focus when its target is started")
    func controllerMayOwnFocusAtStart() throws {
        let (scroller, environment, poster) = try make(
            observation(frontmost: ProcessInfo.processInfo.processIdentifier))
        try scroller.start()
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .scrolled)
        environment.current = observation(frontmost: targetPID)
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .scrolled)
        environment.current = observation(frontmost: 555)
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .stopped(.frontmostAppChanged))
        #expect(poster.posts.count == 2)
    }

    @Test("A failed event post stops scrolling")
    func postFailureStops() throws {
        let (scroller, _, poster) = try make()
        poster.succeeds = false
        try scroller.start()
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .stopped(.eventPostFailed))
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .stopped(.eventPostFailed))
        #expect(poster.posts.count == 1)
    }

    @Test("Starting when the environment already changed refuses to run")
    func startChecksPolicy() throws {
        let (scroller, _, poster) = try make(observation(onScreen: false))
        #expect(throws: AutoScrollError.targetUnavailable) { try scroller.start() }
        #expect(scroller.scroll(byPixels: 10, direction: .vertical) == .notRunning)
        #expect(poster.posts.isEmpty)
    }
}
