#if DEBUG
    import AppKit
    import Domain
    import Features
    import MacPlatform
    import RecortiaFixtures

    /// Random mouse and key events on the capture overlays of two displays, judged by what a person sees there
    /// (FR-02): what is captured is the selection that was shown, a selection belongs to one display and one
    /// capture, and only the person changes it. `SelectionPropertyTests` says the same of the geometry alone.
    @MainActor
    enum OverlayWalkScenarios {
        static func walk(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            guard let screen = ScreenChoice.screen() else { throw E2EAbort("no screen is connected") }
            let walk = OverlayWalk(on: screen)
            defer { walk.end() }
            for seed in 0..<60 where walk.problems.count < 5 { try walk.run(seed: UInt64(seed)) }
            context.check(
                "the overlay captures what it shows, whatever the order of events", walk.problems.isEmpty,
                walk.problems.joined(separator: "\n"))
            let seen = walk.seen
            context.check(
                "the events reached every kind of answer",
                seen.commits > 60 && seen.wholeDisplays > 10 && seen.cancels > 30 && seen.lateEvents > 15
                    && seen.tooSmall > 5, "\(seen)")
        }
    }

    @MainActor
    private final class OverlayWalk {
        struct Seen { var commits = 0, wholeDisplays = 0, cancels = 0, lateEvents = 0, tooSmall = 0 }

        enum Event: CaseIterable {
            case press, drag, dragFar, release, modifiers, hover, returnKey, escape, arrow, rightClick, update
            case nextCapture
        }

        /// The mouse button that is down, and whether its press still selects something.
        private struct Press {
            var view: RegionSelectionView
            var point: CGPoint
            var modifiers: NSEvent.ModifierFlags = []
            var isLive = true
        }

        private(set) var problems: [String] = []
        private(set) var seen = Seen()

        private let displays: [DisplayInfo]
        private let overlay: RegionOverlayController
        private var request = RequestID()
        private var press: Press?
        /// The keyboard adjusted the selection: releasing the button no longer captures it.
        private var isHeld = false
        private var commits: [(rect: Rect<DesktopSpace>, display: DisplayInfo)] = []
        private var cancels = 0

        init(on screen: NSScreen) {
            displays = [
                DisplayInfo(
                    id: 101, frame: Rect(x: 0, y: 0, width: 400, height: 300), pointPixelScale: 1,
                    fingerprint: "e2e-walk-a"),
                DisplayInfo(
                    id: 102, frame: Rect(x: -500, y: 0, width: 500, height: 400), pointPixelScale: 2,
                    fingerprint: "e2e-walk-b"),
            ]
            overlay = RegionOverlayController(
                makeWindow: { display, screen in
                    let window = OverlayWindow(display: display, screen: screen)
                    window.alphaValue = 0
                    window.ignoresMouseEvents = true
                    window.setFrame(Self.frame(of: display), display: false)
                    return window
                },
                screenForDisplay: { _ in screen })
            overlay.onCommit = { [weak self] in self?.commits.append((rect: $0, display: $1)) }
            overlay.onCancel = { [weak self] in self?.cancels += 1 }
        }

        func end() { overlay.dismiss() }

        private static func frame(of display: DisplayInfo) -> CGRect {
            CGRect(
                x: display.frame.minX, y: display.frame.minY, width: display.frame.width, height: display.frame.height)
        }

        func run(seed: UInt64) throws {
            var random = SeededGenerator(seed: seed)
            startCapture(closingFirst: false)
            for display in displays {
                let frame = Self.frame(of: display), any = point(in: frame, &random)
                let pointer = CGPoint(
                    x: min(max(any.x, frame.minX), frame.maxX), y: min(max(any.y, frame.minY), frame.maxY))
                if let problem = problem(withPointerAt: pointer) { return problems.append(problem) }
            }
            var events: [Event] = []
            for _ in 0..<40 {
                // A person who pressed the button mostly drags and lets go.
                let likely: [Event] = press == nil ? [.press, .press, .returnKey] : [.drag, .drag, .release]
                let event = (Event.allCases + likely + likely).randomElement(using: &random) ?? .press
                events.append(event)
                guard let problem = try answer(to: event, &random) else { continue }
                problems.append("seed \(seed), \(events.suffix(12).map { "\($0)" }.joined(separator: " ")): \(problem)")
                return
            }
        }

        private func startCapture(closingFirst: Bool) {
            if closingFirst { overlay.dismiss() }
            request = RequestID()
            present(notice: nil)
            press?.isLive = false
            isHeld = false
        }

        private func present(notice: String?) {
            overlay.present(
                request: request, displays: displays, notice: notice, allowsWindowSwitch: false, aspect: .free,
                snapFrames: [])
        }

        /// The pointer can rest on the last edge of a display, which is no part of its frame.
        private func problem(withPointerAt pointer: CGPoint) -> String? {
            let screen = ScreenChoice.pick(
                displays, displayID: nil, pointer: pointer, id: { $0.id }, frame: Self.frame(of:))
            for display in [screen, overlay.window(at: pointer)?.display] {
                guard let display, Self.frame(of: display).insetBy(dx: -1, dy: -1).contains(pointer) else {
                    return "the pointer at \(pointer) is taken to be on display \(display.map { "\($0.id)" } ?? "none")"
                }
            }
            return nil
        }

        // MARK: What is on screen

        /// The selection each display shows.
        private var shown: [CGDirectDisplayID: Rect<DisplaySpace>] {
            Dictionary(
                uniqueKeysWithValues: overlay.presentedWindows.compactMap { window in
                    window.selectionView.selection.map { (window.display.id, $0) }
                })
        }

        private func isLargeEnough(_ rect: Rect<DisplaySpace>) -> Bool {
            min(rect.width, rect.height) >= RegionSelection.minimumSide
        }

        // MARK: Events

        /// Sends one event, and says which rule the answer broke.
        private func answer(to event: Event, _ random: inout SeededGenerator) throws -> String? {
            guard
                let window = overlay.presentedWindows.sorted(by: { $0.display.id < $1.display.id })
                    .randomElement(using: &random)
            else { return "no overlay is on screen" }
            let before = shown
            commits = []
            cancels = 0
            var mayChange = false
            var captured: [(rect: Rect<DesktopSpace>, display: DisplayInfo)] = []
            switch event {
            case .press:
                guard press == nil else { return nil }
                let view = window.selectionView
                press = Press(view: view, point: point(in: view.bounds, &random), modifiers: modifiers(&random))
                try send(.leftMouseDown)
                isHeld = false
                mayChange = true
                if shown.keys.contains(where: { $0 != window.display.id }) {
                    return "a press on one display left a selection on the other"
                }
            case .drag, .dragFar:
                guard let view = press?.view else { return nil }
                let bounds = event == .drag ? view.bounds : view.bounds.insetBy(dx: -200, dy: -200)
                let point = point(in: bounds, &random)
                press?.point = point
                try send(.leftMouseDragged)
                mayChange = press?.isLive == true && !isHeld
            case .release:
                guard let released = press else { return nil }
                if released.isLive, !isHeld {
                    captured = before.filter { isLargeEnough($0.value) }.compactMap(desktop)
                    mayChange = true
                }
                try send(.leftMouseUp)
                press = nil
                if released.isLive, !isHeld, !shown.isEmpty {
                    return "a selection stayed after the button was released"
                }
            case .modifiers:
                guard press != nil else { return nil }
                press?.modifiers = modifiers(&random)
                try send(.flagsChanged)
                mayChange = press?.isLive == true && !isHeld
                let changed = shown
                try send(.leftMouseDragged)
                if mayChange, shown != changed { return "a modifier key changed nothing until the pointer moved" }
            case .hover:
                window.selectionView.mouseEntered(
                    with: try E2EActions.mouseEvent(
                        .mouseMoved, at: point(in: window.selectionView.bounds, &random), in: window.selectionView))
            case .returnKey:
                if let selected = before.first {
                    captured = [selected].filter { isLargeEnough($0.value) }.compactMap(desktop)
                    if captured.isEmpty { seen.tooSmall += 1 }
                } else if let display = keyWindow?.display {
                    captured = [(rect: display.frame, display: display)]
                    seen.wholeDisplays += 1
                }
                try type(36, "\r")
                mayChange = !captured.isEmpty
                if mayChange {
                    press?.isLive = false
                    if !shown.isEmpty { return "a selection stayed after Return captured it" }
                }
            case .escape:
                try type(53, "\u{1B}")
                guard cancels == 1, commits.isEmpty else { return "Escape cancelled \(cancels) times" }
                seen.cancels += 1
                startCapture(closingFirst: true)
                return shown.isEmpty ? nil : "a selection stayed after Escape"
            case .arrow:
                guard let selected = before.first else { return nil }
                try type(123 + UInt16(Int.random(in: 0...3, using: &random)), "")
                if isLargeEnough(selected.value) { isHeld = true }
                mayChange = isHeld
            case .rightClick:
                guard !before.isEmpty else { return nil }
                window.selectionView.rightMouseDown(
                    with: try E2EActions.mouseEvent(
                        .rightMouseDown, at: point(in: window.selectionView.bounds, &random), in: window.selectionView))
                if !shown.isEmpty { return "a right-click left a selection" }
                press?.isLive = false
                isHeld = false
                mayChange = true
            case .update:
                // The list of windows arrives, or a notice: nothing the person did.
                present(notice: Bool.random(using: &random) ? "Notice" : nil)
            case .nextCapture:
                if press != nil { seen.lateEvents += 1 }
                // Closing the windows takes most of the time of this scenario; Escape always does it.
                startCapture(closingFirst: Int.random(in: 0...4, using: &random) == 0)
                if !shown.isEmpty { return "the next capture started with a selection" }
                mayChange = true
            }
            return verdict(before, mayChange: mayChange, captured)
        }

        private func verdict(
            _ before: [CGDirectDisplayID: Rect<DisplaySpace>], mayChange: Bool,
            _ captured: [(rect: Rect<DesktopSpace>, display: DisplayInfo)]
        ) -> String? {
            let after = shown
            guard after.count <= 1 else { return "both displays show a selection" }
            guard mayChange || after == before else {
                return "the selection changed from \(before) to \(after) without the person"
            }
            guard commits.map(\.display.id) == captured.map(\.display.id), commits.map(\.rect) == captured.map(\.rect)
            else { return "captured \(commits.map(\.rect)) while \(before) was shown" }
            guard cancels == 0 else { return "the capture was cancelled" }
            seen.commits += commits.count
            for window in overlay.presentedWindows where window.frame != Self.frame(of: window.display) {
                return "the overlay of display \(window.display.id) moved to \(window.frame)"
            }
            return nil
        }

        private func desktop(_ selected: (key: CGDirectDisplayID, value: Rect<DisplaySpace>)) -> (
            rect: Rect<DesktopSpace>, display: DisplayInfo
        )? {
            guard let display = displays.first(where: { $0.id == selected.key }) else { return nil }
            let rect = selected.value
            return (
                Rect(
                    x: display.frame.minX + rect.minX, y: display.frame.minY + rect.minY, width: rect.width,
                    height: rect.height), display
            )
        }

        /// Sends the event to the view that got the press, as AppKit does until the button is up.
        private func send(_ type: NSEvent.EventType) throws {
            guard let press else { return }
            guard type != .flagsChanged else {
                guard let event = keyEvent(.flagsChanged, 56, "", in: press.view.window, press.modifiers) else {
                    throw E2EAbort("could not synthesize a modifier event")
                }
                return press.view.flagsChanged(with: event)
            }
            let event = try E2EActions.mouseEvent(type, at: press.point, in: press.view, modifiers: press.modifiers)
            switch type {
            case .leftMouseDown: press.view.mouseDown(with: event)
            case .leftMouseDragged: press.view.mouseDragged(with: event)
            default: press.view.mouseUp(with: event)
            }
        }

        private var keyWindow: OverlayWindow? { overlay.presentedWindows.first(where: \.isKeyWindow) }

        private func type(_ code: UInt16, _ characters: String) throws {
            guard let window = keyWindow else { throw E2EAbort("no overlay has the keyboard") }
            guard let event = keyEvent(.keyDown, code, characters, in: window, []) else {
                throw E2EAbort("could not synthesize a key event")
            }
            window.selectionView.keyDown(with: event)
        }

        private func keyEvent(
            _ type: NSEvent.EventType, _ code: UInt16, _ characters: String, in window: NSWindow?,
            _ modifiers: NSEvent.ModifierFlags
        ) -> NSEvent? {
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window?.windowNumber ?? 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        }

        // MARK: Random input

        /// Any point, one on an edge, or one next to the last press, which makes a selection that is too small.
        private func point(in bounds: CGRect, _ random: inout SeededGenerator) -> CGPoint {
            if let press, Int.random(in: 0...5, using: &random) == 0 {
                return CGPoint(x: press.point.x + 0.25, y: press.point.y + 0.25)
            }
            func value(_ low: CGFloat, _ high: CGFloat) -> CGFloat {
                switch Int.random(in: 0...7, using: &random) {
                case 0: low
                case 1: high
                default: CGFloat.random(in: low...high, using: &random).rounded()
                }
            }
            return CGPoint(x: value(bounds.minX, bounds.maxX), y: value(bounds.minY, bounds.maxY))
        }

        private func modifiers(_ random: inout SeededGenerator) -> NSEvent.ModifierFlags {
            [[], [], .shift, .option, .command].randomElement(using: &random) ?? []
        }
    }
#endif
