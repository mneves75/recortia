import AppKit
import ApplicationServices
import Domain
import Features
import MacPlatform

struct ScrollWindowBinding: Equatable {
    let sessionID: UUID
    let windowID: CGWindowID
}

@MainActor
protocol AutoScrollDriving: AnyObject {
    func start() throws(AutoScrollError)
    func scroll(byPixels pixels: Int, direction: ScrollCaptureDirection) -> AutoScrollStepResult
    func stop(reason: AutoScrollStopReason)
}

extension AutoScroller: AutoScrollDriving {}

/// Adapts MacPlatform's single-use `ScrollFrameSource` to the session protocol: each `start`
/// builds a new bounded stream for the chosen region; frames after `stop()` throw `.canceled`.
final class LiveScrollFrames: ScrollFrameSourceService {
    private var source: ScrollFrameSource?
    private var iterator: AsyncStream<CGImage>.AsyncIterator?
    private var sessionID = UUID()

    var boundWindowBinding: ScrollWindowBinding? {
        guard let windowID = source?.boundWindowID else { return nil }
        return ScrollWindowBinding(sessionID: sessionID, windowID: windowID)
    }

    func start(_ target: CaptureTarget) async throws(CaptureError) {
        stopSynchronously()
        guard let (region, display) = Self.region(for: target) else { throw .targetUnavailable }
        let source = ScrollFrameSource(region: region, display: display)
        self.source = source
        sessionID = UUID()
        iterator = source.frames.makeAsyncIterator()
        try await source.start()
    }

    func nextFrame() async throws(CaptureError) -> CGImage {
        guard let source, var iterator else { throw .canceled }
        let frame = await iterator.next(isolation: #isolation)
        // A stop and a new start may have run during the await; never overwrite the new iterator.
        guard self.source === source else { throw .canceled }
        self.iterator = iterator
        if let frame, await source.ensureTargetCurrent() { return frame }
        switch source.state {
        case .stopped(.failed(let error)): throw error
        case .stopped(.displayChanged): throw .displayChanged
        case .stopped(.targetChanged): throw .targetUnavailable
        default: throw .canceled
        }
    }

    func stop() {
        stopSynchronously()
    }

    private func stopSynchronously() {
        guard let source else { return }
        self.source = nil
        iterator = nil
        Task { await source.stop() }
    }

    static func region(for target: CaptureTarget) -> (Rect<DesktopSpace>, DisplayInfo)? {
        switch target {
        case .region(let rect, let display):
            guard let clamped = DesktopGeometry.clamp(rect, to: display) else { return nil }
            return (clamped, display)
        case .display(let display):
            return (display.frame, display)
        case .window(let window):
            guard let display = DesktopGeometry.displays().first(where: { $0.id == window.displayID }),
                let clamped = DesktopGeometry.clamp(window.frame, to: display)
            else {
                return nil
            }
            return (clamped, display)
        }
    }
}

/// Targeted automatic scrolling (FR-10, ADR-002). The scroller is created on the first step for
/// the frame source's bound window, and stops on any focus/target change.
final class LiveAutoScroll: AutoScrollService {
    /// Points per step: less than a typical viewport so consecutive frames overlap for matching.
    static let stepPoints = 240

    private let binding: @MainActor () -> ScrollWindowBinding?
    private let isEnabled: @MainActor () -> Bool
    private let windows: @MainActor () async throws(CaptureError) -> [WindowInfo]
    private let frontmost: @MainActor (Point<DesktopSpace>) -> CGWindowID?
    private let makeDriver:
        @MainActor (WindowInfo, DisplayInfo, Point<DesktopSpace>) throws(AutoScrollError) -> any AutoScrollDriving
    private var scroller: (any AutoScrollDriving)?
    private var scrollerBinding: ScrollWindowBinding?
    private var boundOwnerPID: pid_t?
    private var generation = UUID()

    convenience init(frames: LiveScrollFrames, isEnabled: @escaping @MainActor () -> Bool = { true }) {
        self.init(binding: { frames.boundWindowBinding }, isEnabled: isEnabled)
    }

    init(
        binding: @escaping @MainActor () -> ScrollWindowBinding?,
        isEnabled: @escaping @MainActor () -> Bool = { true },
        windows: @escaping @MainActor () async throws(CaptureError) -> [WindowInfo] = {
            try await ScreenCaptureService().windows()
        },
        frontmost: @escaping @MainActor (Point<DesktopSpace>) -> CGWindowID? = ScrollFrameSource.frontmostWindowID(at:),
        makeDriver:
            @escaping @MainActor (WindowInfo, DisplayInfo, Point<DesktopSpace>) throws(AutoScrollError) ->
            any AutoScrollDriving = {
                try AutoScroller(target: $0, display: $1, scrollPoint: $2)
            }
    ) {
        self.binding = binding
        self.isEnabled = isEnabled
        self.windows = windows
        self.frontmost = frontmost
        self.makeDriver = makeDriver
    }

    /// ScrollSessionModel's autoStepOwner serializes steps, including the first driver creation.
    func step(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> AutoScrollStep {
        guard isEnabled(), let expected = binding(), !Task.isCancelled else {
            stop()
            return .targetLost
        }
        if case .window(let chosen) = target, chosen.id != expected.windowID {
            stop()
            return .targetLost
        }
        guard let (region, _) = LiveScrollFrames.region(for: target),
            frontmost(Point(x: region.midX, y: region.midY)) == expected.windowID
        else {
            stop()
            return .targetLost
        }
        if scroller == nil {
            let request = generation
            guard let (created, ownerPID) = await makeScroller(for: target, binding: expected, generation: request)
            else {
                return .targetLost
            }
            guard isEnabled(), generation == request, !Task.isCancelled, binding() == expected,
                frontmost(Point(x: region.midX, y: region.midY)) == expected.windowID
            else {
                created.stop(reason: .requested)
                return .targetLost
            }
            do { try created.start() } catch { return .targetLost }
            scroller = created
            scrollerBinding = expected
            boundOwnerPID = ownerPID
        }
        guard isEnabled(), let scroller, scrollerBinding == expected else {
            stop()
            return .targetLost
        }
        switch scroller.scroll(byPixels: Self.stepPoints, direction: direction) {
        case .scrolled: return .scrolled
        case .notRunning, .stopped: return .targetLost
        }
    }

    func stop() {
        generation = UUID()
        scroller?.stop(reason: .requested)
        scroller = nil
        scrollerBinding = nil
        boundOwnerPID = nil
    }

    /// The longest one Accessibility message may block; `isAtEndTotalBudget` bounds the whole walk.
    private nonisolated static let axMessagingTimeout: Float = 0.05
    private nonisolated static let isAtEndTotalBudget: Duration = .milliseconds(250)

    /// Reads the scroll bar for `direction` (vertical, or horizontal) of the scroll area under the
    /// capture region's center through Accessibility (granted for automatic mode). Runs off the
    /// main actor with a bounded per-message timeout and total budget, and only inspects elements
    /// belonging to the session's bound target PID. nil when there is none or it cannot be read.
    func isAtEnd(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> Bool? {
        guard AccessibilityPermission.isTrusted, !Task.isCancelled,
            let expected = binding(),
            let ownerPID = resolveBoundOwnerPID(for: target, binding: expected),
            let (region, _) = LiveScrollFrames.region(for: target)
        else { return nil }
        return await Self.queryIsAtEnd(
            point: CGPoint(x: region.midX, y: region.midY), direction: direction, expectedPID: ownerPID)
    }

    private func resolveBoundOwnerPID(for target: CaptureTarget, binding expected: ScrollWindowBinding) -> pid_t? {
        if scrollerBinding == expected, let boundOwnerPID, boundOwnerPID > 0 { return boundOwnerPID }
        if case .window(let info) = target, info.id == expected.windowID, info.ownerPID > 0 {
            return info.ownerPID
        }
        return Self.windowOwnerPID(expected.windowID)
    }

    private static func windowOwnerPID(_ windowID: CGWindowID) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
            let first = list.first,
            let pid = first[kCGWindowOwnerPID as String] as? NSNumber,
            pid.int32Value > 0
        else { return nil }
        return pid_t(pid.int32Value)
    }

    @concurrent
    private static func queryIsAtEnd(
        point: CGPoint, direction: ScrollCaptureDirection, expectedPID: pid_t
    ) async -> Bool? {
        let deadline = ContinuousClock.now + isAtEndTotalBudget
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, axMessagingTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
            var element = hit
        else { return nil }
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(element, &hitPID) == .success, hitPID == expectedPID else { return nil }
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        for _ in 0..<24 {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            if attribute(kAXRoleAttribute, of: element) as? String == kAXScrollAreaRole as String {
                let barName =
                    direction == .horizontal ? kAXHorizontalScrollBarAttribute : kAXVerticalScrollBarAttribute
                guard let bar = Self.element(barName, of: element) else { return nil }
                var barPID: pid_t = 0
                guard AXUIElementGetPid(bar, &barPID) == .success, barPID == expectedPID else { return nil }
                AXUIElementSetMessagingTimeout(bar, axMessagingTimeout)
                guard let value = attribute(kAXValueAttribute, of: bar) as? NSNumber else { return nil }
                return value.doubleValue >= 0.995
            }
            guard let parent = Self.element(kAXParentAttribute, of: element) else { return nil }
            var parentPID: pid_t = 0
            guard AXUIElementGetPid(parent, &parentPID) == .success, parentPID == expectedPID else { return nil }
            AXUIElementSetMessagingTimeout(parent, axMessagingTimeout)
            element = parent
        }
        return nil
    }

    private nonisolated static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private nonisolated static func element(_ name: String, of element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, of: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value as AnyObject, to: AXUIElement.self)
    }

    private func makeScroller(
        for target: CaptureTarget, binding expected: ScrollWindowBinding, generation request: UUID
    ) async -> (any AutoScrollDriving, pid_t)? {
        guard let (region, display) = LiveScrollFrames.region(for: target) else { return nil }
        let center = Point<DesktopSpace>(x: region.midX, y: region.midY)
        let candidates = (try? await windows()) ?? []
        guard generation == request, !Task.isCancelled, binding() == expected,
            frontmost(center) == expected.windowID,
            let window = candidates.first(where: { $0.id == expected.windowID }),
            let driver = try? makeDriver(window, display, center)
        else { return nil }
        return (driver, window.ownerPID)
    }

}
