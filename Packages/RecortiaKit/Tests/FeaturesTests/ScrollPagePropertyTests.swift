import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform
import Testing

@testable import Features

// A scrolling capture of a page that exists: it has a length, a place it is scrolled to, it can be
// slow, move in two parts or stand still for a while, and the person can scroll it as well. Whatever
// happens, in whatever order, the result must be what was on that page. The rules are about the page
// and the picture, not about the steps, timers or flags of the session.
@Suite("A scrolling capture shows the page it was taken from")
@MainActor
struct ScrollPagePropertyTests {
    @Test("Nothing is skipped, nothing missing goes unsaid, and scrolling reaches the end", arguments: 0..<8)
    func captures(group: Int) async throws {
        var ends: [String: Int] = [:]
        for seed in group * 40..<(group + 1) * 40 {
            var rng = SplitMix64(seed: UInt64(seed) &+ 0x5C10)
            let capture = Capture(using: &rng)
            await capture.open()
            for _ in 0..<Int.random(in: 4...40, using: &rng) where capture.isRunning {
                await capture.happen(Event.often.randomElement(using: &rng) ?? .time)
            }
            if capture.isRunning, Int.random(in: 0..<4, using: &rng) == 0 || !capture.isAutomatic {
                await capture.happen(.stop)
            }
            await capture.finishInPeace()
            let broken = capture.broken
            guard broken.isEmpty else {
                Issue.record("seed \(seed), \(capture.story): \(broken.joined(separator: "; "))")
                return
            }
            ends[capture.ending, default: 0] += 1
            capture.model.discard()
        }
        // The rules say nothing when captures of one kind never happen.
        for ending in ["the whole page", "stopped", "partial"] { #expect(ends[ending, default: 0] > 0, "\(ends)") }
    }
}

/// What can happen while the page is captured.
private enum Event: String, CaseIterable {
    /// Something else than its place changed on the page, such as a cursor.
    case blinks
    case matchEnds, matchEndsLate
    case stepMoves, stepHalfMoves, stepLands
    case time, longTime
    case pause, resume
    case readerScrolls, readerGoesBack, readerJumps
    case stalls, moves
    /// It loads more when its end comes near.
    case grows
    case stop

    /// A capture gets far, and a step is tried again, only when the ordinary ones come more often.
    static let often = allCases + [.matchEnds, .matchEnds, .stepLands, .stepLands, .time, .time, .longTime, .blinks]
}

@MainActor
private final class Page {
    static let view = 100, step = 60, overlap = 20
    private(set) var length: Int
    private(set) var hasGrown = false
    /// Whether the app that shows the page can tell that it is at its end.
    let tellsItsEnd: Bool
    /// Something on it changes all the time, such as a film: there is always another view.
    let isRestless: Bool
    var place = 0
    var isStalled = false { didSet { if isStalled { hasStalled = true } } }
    private(set) var hasStalled = false
    /// How often the reader scrolled it or paused.
    var disturbances = 0
    /// Something else on it changed. A view of that can wait behind a step and be read after it; the session
    /// takes it for the answer, scrolls again and stays a step ahead. When a view between two steps is then
    /// lost as well, the capture pauses and says that it cannot join the next one.
    var hasBlinked = false

    init(using rng: inout SplitMix64) {
        length = Int.random(in: 120...700, using: &rng)
        tellsItsEnd = Int.random(in: 0..<4, using: &rng) > 0
        isRestless = Int.random(in: 0..<4, using: &rng) == 0
    }

    var end: Int { length - Self.view }
    func scroll(by distance: Int) { place = min(end, max(0, place + distance)) }
    func grow() { (length, hasGrown) = (length + 80, true) }
}

/// The screen: a few of the newest views wait until they are taken, each one with its place on the page.
@MainActor
private final class Screen: ScrollFrameSourceService {
    private var views: [CGImage] = []
    private let waiting = Pending<Result<CGImage, CaptureError>>()

    func start(_ target: CaptureTarget) async throws(CaptureError) { views = [] }
    func stop() { while waiting.resolve(.failure(.canceled)) {} }

    func nextFrame() async throws(CaptureError) -> CGImage {
        if !views.isEmpty { return views.removeFirst() }
        return try await waiting.wait().get()
    }

    func show(_ place: Int, after disturbances: Int) {
        guard let view = makeImage(width: disturbances + 1, height: place + 1) else { return }
        if waiting.resolve(.success(view)) { return }
        views = (views + [view]).suffix(2)
    }

    var hasView: Bool { !views.isEmpty }
}

/// Joins views by their place: it can tell every place apart, as with a page without repeats.
@MainActor
private final class Joiner: ScrollStitchService {
    let page: Page
    let fixedEndLength: Int
    let matches = Pending<Void>()
    private(set) var places: [Int] = []
    private(set) var isMissingAView = false
    private(set) var skipped: String?
    private var stationary = 0
    /// The disturbances there had been when the last new view was joined. Only between two views without
    /// any is a gap the session's own fault.
    private var joinedAfter = 0

    init(page: Page, fixedEndLength: Int) { (self.page, self.fixedEndLength) = (page, fixedEndLength) }

    var acceptedFrameCount: Int { places.count }
    var length: Int { places.isEmpty ? 0 : Page.view + places[places.count - 1] - places[0] }
    var outputSize: PixelSize { PixelSize(width: 8, height: length) }
    var endOfPageDetected: Bool { !places.isEmpty && stationary >= ScrollStitcher.endOfPageStationaryFrames }

    func reset(direction: ScrollCaptureDirection) {
        (places, stationary, isMissingAView) = ([], 0, false)
    }

    func append(_ frame: CGImage, elapsed: Duration) async -> ScrollAppendResult {
        await matches.wait()
        let place = frame.height - 1, disturbances = frame.width - 1
        guard let last = places.last else {
            (places, joinedAfter) = ([place], disturbances)
            return .accepted(offset: 0)
        }
        if place == last {
            stationary += 1
            isMissingAView = false
            return .stationary
        }
        stationary = 0
        guard place > last, place - last <= Page.view - Page.overlap else {
            isMissingAView = true
            if disturbances == joinedAfter, !page.hasBlinked { skipped = "from \(last) to \(place)" }
            return .ambiguous(place < last ? .reversedDirection : .ambiguousMatch)
        }
        places.append(place)
        joinedAfter = disturbances
        isMissingAView = false
        return .accepted(offset: place - last)
    }

    func preview(maxLength: Int) async -> CGImage? { makeImage() }
    func assemble() async throws -> CGImage { try #require(makeImage(width: 8, height: max(1, length))) }
}

@MainActor
private final class Scroller: AutoScrollService {
    let page: Page
    let landing = Pending<Void>()
    private(set) var left = 0
    /// How many views were joined, and what had happened to the page, when it last said that it was at its end.
    private var saidEnd: (views: Int, disturbances: Int)?
    private(set) var wentPastEnd = false
    private let joiner: Joiner

    init(page: Page, joiner: Joiner) { (self.page, self.joiner) = (page, joiner) }

    func step(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> AutoScrollStep {
        // The live one gives up when the task that asked for the step is canceled, before or during it.
        guard !Task.isCancelled else { return .targetLost }
        // What is around the page would scroll instead.
        if let saidEnd, saidEnd == (joiner.acceptedFrameCount, page.disturbances), page.place == page.end {
            wentPastEnd = true
        }
        left = Page.step
        await landing.wait()
        guard !Task.isCancelled else { return .targetLost }
        move(left)
        return .scrolled
    }

    /// A page that stands still ignores the step.
    func move(_ distance: Int) {
        let distance = min(left, distance)
        left -= distance
        if !page.isStalled { page.scroll(by: distance) }
    }

    func stop() {}
    func isAtEnd(_ target: CaptureTarget, direction: ScrollCaptureDirection) async -> Bool? {
        guard page.tellsItsEnd else { return nil }
        saidEnd = page.place == page.end ? (joiner.acceptedFrameCount, page.disturbances) : nil
        return page.place == page.end
    }
}

@MainActor
private final class Capture {
    let page: Page, screen = Screen(), joiner: Joiner, scroller: Scroller
    let clock = ManualClock()
    let settings = SettingsStore(storage: MemoryPreferenceStorage())
    let model: ScrollSessionModel
    let isAutomatic: Bool
    /// The person stops it right after Resume, while the next view is still being matched.
    private let isHasty: Bool
    private var events: [Event] = []
    private var shown = -1
    private var stopped = false, isStuck = false

    init(using rng: inout SplitMix64) {
        page = Page(using: &rng)
        joiner = Joiner(page: page, fixedEndLength: Bool.random(using: &rng) ? 12 : 0)
        scroller = Scroller(page: page, joiner: joiner)
        isAutomatic = Int.random(in: 0..<4, using: &rng) > 0
        isHasty = Int.random(in: 0..<4, using: &rng) == 0
        settings.update { [isAutomatic] in $0.automaticScrollingEnabled = isAutomatic }
        model = ScrollSessionModel(
            frames: screen, stitcher: joiner, autoScroller: scroller,
            accessibility: FakeAccessibilityPermission(isTrusted: true),
            screenPermission: FakeScreenPermission(isGranted: true), assets: FakeAssetService(), clock: clock,
            settings: settings)
    }

    var story: String {
        "\(isAutomatic ? "automatic" : "manual"), \(page.length) long\(page.tellsItsEnd ? "" : ", end unknown")\(page.isRestless ? ", restless" : ""), \(events.map(\.rawValue).joined(separator: " "))"
    }

    var isPaused: Bool { if case .paused = model.state { true } else { false } }
    var isRunning: Bool { model.state == .collecting || isPaused }

    func open() async {
        _ = await model.begin()
        model.chooseTarget(
            .region(Rect(x: 0, y: 0, width: 8, height: 100), display: TestFixtures.primaryDisplay))
        model.start()
        await drain(40)
        await draw()
    }

    func happen(_ event: Event) async {
        events.append(event)
        switch event {
        case .blinks: blink()
        case .matchEnds, .matchEndsLate: joiner.matches.resolve(())
        case .stepMoves, .stepLands: scroller.landing.resolve(())
        case .stepHalfMoves: if scroller.landing.waiterCount > 0 { scroller.move(Page.step / 2) }
        case .time: await pass(0.4)
        case .longTime: await pass(1.5)
        case .pause:
            model.pause()
            page.disturbances += 1
        case .resume: model.resume()
        case .readerScrolls: scrollByReader(35)
        case .readerGoesBack: scrollByReader(-45)
        case .readerJumps: scrollByReader(170)
        case .stalls: page.isStalled = true
        case .moves: page.isStalled = false
        case .grows: page.grow()
        case .stop: stop()
        }
        await drain(24)
        await draw()
    }

    /// The screen shows a page that moved at once, long before a step counts as unanswered.
    private func draw() async {
        guard page.place != shown else { return }
        show()
        await drain(24)
    }

    private func pass(_ seconds: Double) async {
        if page.isRestless {
            blink()
            await drain(24)
        }
        clock.advance(bySeconds: seconds)
    }

    private func blink() {
        page.hasBlinked = true
        show()
    }

    private func stop() {
        if isRunning { stopped = true }
        model.stop()
    }

    private func scrollByReader(_ distance: Int) {
        page.disturbances += 1
        page.scroll(by: distance)
    }

    private func show() {
        shown = page.place
        screen.show(page.place, after: page.disturbances)
    }

    /// Nothing disturbs the capture any more. The person goes back to the last view that was joined when
    /// it paused, and continues. Time passes only when nothing else is left to happen.
    func finishInPeace() async {
        page.isStalled = false
        for _ in 0..<400 {
            await drain(24)
            await draw()
            guard isRunning || model.isPreparingPreview || joiner.matches.waiterCount > 0 else { return }
            if joiner.matches.waiterCount > 0 {
                joiner.matches.resolve(())
            } else if isPaused {
                page.disturbances += 1
                page.place = joiner.places.last ?? page.place
                show()
                model.resume()
                guard isHasty else { continue }
                await drain(24)
                stop()
            } else if scroller.landing.waiterCount > 0 {
                scroller.landing.resolve(())
            } else if !isAutomatic {
                stop()
            } else {
                await pass(1.5)
            }
        }
        isStuck = true
    }

    var ending: String {
        model.partialReason != nil ? "partial" : stopped ? "stopped" : "the whole page"
    }

    var broken: [String] {
        var broken: [String] = []
        if isStuck { broken.append("it never ends") }
        if scroller.wentPastEnd { broken.append("it scrolled on after the page had said that this is its end") }
        if let skipped = joiner.skipped { broken.append("the page was scrolled past the last view, \(skipped)") }
        guard model.state == .reviewing else {
            if joiner.places.isEmpty, case .failed = model.state { return broken }
            return broken + ["it ended as \(model.state) with \(joiner.places.count) views"]
        }
        var length = Page.view, seams: [Int] = []
        for (one, next) in zip(joiner.places, joiner.places.dropFirst()) {
            seams.append(length - joiner.fixedEndLength)
            length += next - one
        }
        if model.seams != seams { broken.append("the seams are at \(model.seams), not at \(seams)") }
        if model.outputSize.height != length { broken.append("it is \(model.outputSize) and not \(length) long") }
        if joiner.isMissingAView, model.partialReason == nil {
            broken.append("a view is missing and it does not say so")
        }
        if !joiner.isMissingAView, case .ambiguous? = model.partialReason {
            broken.append("it says that a view is missing, and none is")
        }
        // When a page cannot tell its end, nobody knows that it grew after the last step.
        guard !stopped, page.tellsItsEnd || !page.hasGrown else { return broken }
        // Without Stop, the page ends it. A part that the reader scrolled past while it was paused is
        // missing, as is the rest of a page that stood still for several steps, and then it says so.
        let reason = String(describing: model.partialReason)
        if joiner.places.last != page.end {
            if model.partialReason != .stoppedMoving || (page.disturbances == 0 && !page.hasStalled) {
                broken.append("it ended by itself at \(joiner.places.last ?? 0) of \(page.end), \(reason)")
            }
        } else if model.partialReason != (page.tellsItsEnd ? nil : .stoppedMoving) {
            broken.append("the whole page is there, but it says \(reason)")
        }
        return broken
    }
}
