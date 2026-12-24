import AppKit
import Domain
import Features
import Imaging
import MacPlatform

extension DisplayInfo {
    /// The AppKit screen for this display, matched by display ID (never by index).
    var screen: NSScreen? {
        NSScreen.screens.first { screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return number?.uint32Value == id
        }
    }

    var localizedName: String {
        screen?.localizedName ?? String(localized: "Display \(id)")
    }
}

/// One borderless overlay window per display for region selection (FR-02). A selection starts
/// on one display and is clamped to it, with a visible explanation when the pointer leaves it.
///
/// With pre-building (A-13 step 2) every display keeps a hidden, policy-applied panel that a
/// capture orders in instead of constructing one; dismissal hides it again for the next capture.
final class RegionOverlayController {
    /// The shipped default (decisions 2026-11-21, A-13 step 2): showing an overlay is mostly
    /// constructing its full-screen panel, so it is pre-built. Unproven until a native run.
    static let prebuildsByDefault = true

    var onCommit: ((Rect<DesktopSpace>, DisplayInfo) -> Void)?
    var onCancel: (() -> Void)?
    /// Space, as in the macOS Screenshot app: continue as a window selection.
    var onSwitchToWindow: (() -> Void)?
    var onAspectChange: ((SelectionAspect) -> Void)?
    var onFreezeToggle: ((DisplayInfo?) -> Void)?
    var isFrozenActive: (() -> Bool)?

    private var windows: [CGDirectDisplayID: OverlayWindow] = [:]
    private var presentedRequest: RequestID?
    private var displayOrder: [CGDirectDisplayID] = []
    private let screenForDisplay: (DisplayInfo) -> NSScreen?
    private let pool: WindowSparePool<DisplayInfo, OverlayWindow>
    private var preparedDisplays: [DisplayInfo] = []
    /// A panel closed after a freeze left its display without a spare.
    private var needsReplacement = false

    init(
        prebuilds: Bool = RegionOverlayController.prebuildsByDefault,
        makeWindow: @escaping (DisplayInfo, NSScreen) -> OverlayWindow = { OverlayWindow(display: $0, screen: $1) },
        screenForDisplay: @escaping (DisplayInfo) -> NSScreen? = { $0.screen }
    ) {
        self.screenForDisplay = screenForDisplay
        pool = WindowSparePool(isEnabled: prebuilds) { display in
            screenForDisplay(display).map { makeWindow(display, $0) }
        }
    }

    var isPresented: Bool { !windows.isEmpty }

    /// The panels on screen now, for measurement.
    var presentedWindows: [OverlayWindow] { Array(windows.values) }

    /// The hidden panel kept for `display`, if any.
    func spare(for display: DisplayInfo) -> OverlayWindow? { pool.spare(for: display) }

    /// Builds and draws a hidden panel for each display, replacing those of displays that changed
    /// or went away. Does nothing without pre-building.
    func prepare(displays: [DisplayInfo]) {
        preparedDisplays = displays
        pool.prepare(displays, taken: Set(windows.values.map(\.display)))
        for display in displays { pool.spare(for: display)?.displayIfNeeded() }
    }

    /// Shows the overlays, or updates those on screen. When `request` changes, a new capture took
    /// them over, so what the previous one had selected goes.
    func present(
        request: RequestID? = nil, displays: [DisplayInfo], notice: String?, allowsWindowSwitch: Bool,
        aspect: SelectionAspect?, snapFrames: [Rect<DesktopSpace>], allowsFreeze: Bool = false,
        freeze: CaptureCoordinator.RegionFreeze? = nil
    ) {
        if request != presentedRequest {
            presentedRequest = request
            for window in windows.values { window.selectionView.resetSelection() }
        }
        displayOrder = displays.map(\.id)
        let wanted = Set(displayOrder)
        for (id, window) in windows where !wanted.contains(id) {
            hide(window)
            windows[id] = nil
        }
        for display in displays {
            guard let screen = screenForDisplay(display) else { continue }
            if let existing = windows[display.id] {
                if existing.display == display {
                    existing.reanchorForPresentation(on: screen, syncFrame: true)
                    configure(
                        existing.selectionView, notice, allowsWindowSwitch, aspect, snapFrames, allowsFreeze, freeze)
                    continue
                }
                retire(existing)
                windows[display.id] = nil
            }
            let reused = pool.spare(for: display) != nil
            guard let window = pool.take(display) else { continue }
            let view = window.selectionView
            configure(view, notice, allowsWindowSwitch, aspect, snapFrames, allowsFreeze, freeze)
            view.onSwitchToWindow = { [weak self] in self?.onSwitchToWindow?() }
            view.onCommit = { [weak self] rect, display in self?.onCommit?(rect, display) }
            view.onCancel = { [weak self] in self?.onCancel?() }
            view.onAspectChange = { [weak self] in self?.onAspectChange?($0) }
            view.onRightClickReset = { [weak self] in
                guard let self else { return false }
                let hasAny = self.windows.values.contains {
                    $0.selectionView.hasSelection || $0.selectionView.isActivelyDragging
                }
                guard hasAny else { return false }
                for other in self.windows.values { other.selectionView.clearSelection() }
                return true
            }
            view.onFreezeToggle = { [weak self] in
                guard let self else { return }
                let target = self.window(at: NSEvent.mouseLocation)
                self.onFreezeToggle?(target?.display ?? (self.windows.count == 1 ? display : nil))
            }
            view.isFrozenActive = { [weak self] in self?.isFrozenActive?() ?? false }
            view.onPointerEntered = { [weak self, weak window] in
                guard let self, let window else { return }
                let activeElsewhere = self.windows.values.contains {
                    $0.selectionView.hasSelection || $0.selectionView.isActivelyDragging
                }
                if !activeElsewhere {
                    self.focus(window)
                }
            }
            view.onPointerLeftDisplayChanged = { [weak self, weak view] left in
                guard let self else { return }
                for other in self.windows.values where other.selectionView !== view {
                    other.selectionView.siblingClampNotice = left
                }
            }
            view.onSelectionBegan = { [weak self, weak window] in
                guard let self, let window else { return }
                self.focus(window)
                for other in self.windows.values where other !== window {
                    other.selectionView.clearSelection()
                }
            }
            windows[display.id] = window
            window.reanchorForPresentation(on: screen, syncFrame: reused)
            if reused {
                // Drawn while hidden, so ordering in never shows the previous capture's frame.
                window.displayIfNeeded()
            }
            window.orderFrontRegardless()
        }
        if let activeWindow = windows.values.first(where: {
            $0.selectionView.hasSelection || $0.selectionView.isActivelyDragging
        }) {
            if !activeWindow.isKeyWindow || activeWindow.firstResponder !== activeWindow.selectionView {
                focus(activeWindow)
            }
        } else if !windows.values.contains(where: \.isKeyWindow) {
            focusWindowUnderPointer()
        }
    }

    func dismiss() {
        for window in windows.values { hide(window) }
        windows.removeAll()
        displayOrder.removeAll()
        guard needsReplacement else { return }
        needsReplacement = false
        // On a later main-actor turn, so the capture in progress never waits for the new panel.
        Task { @MainActor [weak self] in
            guard let self, !isPresented else { return }
            prepare(displays: preparedDisplays)
        }
    }

    /// Deterministically resolves the overlay window containing `pointer`, honoring inclusive right/top edges.
    func window(at pointer: CGPoint) -> OverlayWindow? {
        let ordered = displayOrder.compactMap { windows[$0] }
        return ordered.first { $0.frame.contains(pointer) }
            ?? ordered.first { ScreenChoice.containsInclusive($0.frame, pointer) }
            ?? ordered.first
            ?? windows.values.first
    }

    /// Orders `window` out and keeps it for the next capture when pre-building wants it.
    private func hide(_ window: OverlayWindow) {
        window.orderOut(nil)
        window.selectionView.resetSelection()
        // A panel that drew screen pixels is discarded with its backing store.
        if window.selectionView.hasShownFrozenFrame {
            window.close()
            needsReplacement = true
        } else {
            pool.giveBack(window, for: window.display)
        }
    }

    private func retire(_ window: OverlayWindow) {
        window.orderOut(nil)
        window.selectionView.resetSelection()
        window.close()
    }

    private func focus(_ window: OverlayWindow) {
        window.makeKey()
        window.makeFirstResponder(window.selectionView)
    }

    private func focusWindowUnderPointer() {
        guard let target = window(at: NSEvent.mouseLocation) else { return }
        focus(target)
    }

    private func configure(
        _ view: RegionSelectionView, _ notice: String?, _ allowsWindowSwitch: Bool, _ aspect: SelectionAspect?,
        _ snapFrames: [Rect<DesktopSpace>], _ allowsFreeze: Bool, _ freeze: CaptureCoordinator.RegionFreeze?
    ) {
        view.notice = notice
        view.allowsWindowSwitch = allowsWindowSwitch
        view.offersAspect = aspect != nil
        view.aspect = aspect ?? .free
        view.snapFrames = snapFrames
        view.configureFreeze(allowed: allowsFreeze, freeze)
    }
}

final class OverlayWindow: NSPanel {
    let display: DisplayInfo
    let selectionView: RegionSelectionView

    init(display: DisplayInfo, screen: NSScreen) {
        self.display = display
        selectionView = RegionSelectionView(display: display)
        super.init(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        setFrameAutosaveName("")
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // A global shortcut must select the current desktop without activating Recortia's
        // editor in another Space. Nonactivating panels can still own the keyboard responder.
        isFloatingPanel = true
        hidesOnDeactivate = false
        level = .screenSaver
        collectionBehavior = SpacePolicy.joinsAllSpaces.union([.stationary, .ignoresCycle])
        contentView = selectionView
        setFrame(screen.frame, display: false)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Keep full-screen overlay coordinates exact on secondary displays with menu bars,
        // notches, negative origins, or separate Spaces.
        frameRect
    }

    /// Re-asserts Space/level flags on reused panels and re-homes stale screen frames before display.
    func reanchorForPresentation(on screen: NSScreen, syncFrame: Bool) {
        level = .screenSaver
        collectionBehavior = SpacePolicy.joinsAllSpaces.union([.stationary, .ignoresCycle])
        if syncFrame, screen.displayID == display.id, (frame != screen.frame || self.screen?.displayID != display.id) {
            setFrame(screen.frame, display: false)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Draws the dimmed screen, the selection, snap guides, and a size label in the display's real
/// pixels with the aspect control. Release commits the dragged area at once; after an arrow key
/// the selection stays, and Return commits it (A-4).
final class RegionSelectionView: NSView {
    var onCommit: ((Rect<DesktopSpace>, DisplayInfo) -> Void)?
    var onCancel: (() -> Void)?
    var onSwitchToWindow: (() -> Void)?
    var onAspectChange: ((SelectionAspect) -> Void)?
    var onRightClickReset: (() -> Bool)?
    var onFreezeToggle: (() -> Void)?
    var isFrozenActive: (() -> Bool)?
    /// A drag began here, so the other displays' overlays drop their selections.
    var onSelectionBegan: (() -> Void)?
    var onPointerEntered: (() -> Void)?
    var onPointerLeftDisplayChanged: ((Bool) -> Void)?
    var siblingClampNotice = false {
        didSet {
            guard siblingClampNotice != oldValue else { return }
            redraw(everything: true)
        }
    }
    var notice: String? {
        didSet {
            guard notice != oldValue else { return }
            setAccessibilityHelp(accessibilityInstructions)
            redraw(everything: true)
        }
    }
    /// Whether Space switches to a window selection (a plain region capture, not Capture Text).
    var allowsWindowSwitch = false {
        didSet {
            guard allowsWindowSwitch != oldValue else { return }
            setAccessibilityHelp(accessibilityInstructions)
            redraw(everything: true)
        }
    }
    /// Whether the size label offers the aspect control; without it a selection is free.
    var offersAspect = true {
        didSet {
            guard offersAspect != oldValue else { return }
            aspectControl.isHidden = !offersAspect
            selectionDidChange()
        }
    }
    var aspect = SelectionAspect.free {
        didSet {
            guard aspect != oldValue else { return }
            aspectControl.selectedSegment = SelectionAspect.allCases.firstIndex(of: aspect) ?? 0
            if let held {
                self.held = RegionPrecision.fitted(
                    held, to: aspect, within: localBounds, minimumSide: RegionSelection.minimumSide)
            } else if isDragging {
                resolveDrag()
            }
            selectionDidChange()
        }
    }
    /// Other apps' window frames in desktop points; with the display's edges, what a drag snaps to.
    var snapFrames: [Rect<DesktopSpace>] = [] {
        didSet { if isDragging, held == nil { resolveDrag() } }
    }

    private let display: DisplayInfo
    private let aspectControl: AspectControl
    private var anchor: Point<DisplaySpace>?
    private var pointer: Point<DisplaySpace>?
    private var drag: SelectionDrag<DisplaySpace>?
    /// A selection the keyboard adjusted: the pointer no longer drives it, and Return commits it.
    private var held: Rect<DisplaySpace>?
    private var isDragging = false
    private var keys = SelectionKeys()
    private var pointerLeftDisplay = false {
        didSet {
            guard pointerLeftDisplay != oldValue else { return }
            redraw(everything: true)
            onPointerLeftDisplayChanged?(pointerLeftDisplay)
        }
    }
    private var allowsFreeze = false
    private var isFreezing = false
    private var frozenImage: CGImage?
    private var magnifierPointer: CGPoint?
    private var overlayTracking: NSTrackingArea?
    private(set) var hasShownFrozenFrame = false
    private(set) var shownParts = MovingParts()
    private var shownLook = Look.current

    init(display: DisplayInfo) {
        self.display = display
        aspectControl = AspectControl(
            labels: SelectionAspect.allCases.map(Self.title), trackingMode: .selectOne, target: nil, action: nil)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.layoutArea)
        setAccessibilityLabel(String(localized: "Screen area selection"))
        setAccessibilityHelp(instructions)
        aspectControl.target = self
        aspectControl.action = #selector(aspectChosen(_:))
        aspectControl.controlSize = .small
        aspectControl.selectedSegment = 0
        // The overlay keeps the keyboard; the control is for the pointer and VoiceOver.
        aspectControl.refusesFirstResponder = true
        // The overlay is two-tone: the control renders the same in light and dark appearance.
        aspectControl.appearance = NSAppearance(named: .darkAqua)
        aspectControl.setAccessibilityLabel(String(localized: "Aspect ratio"))
        addSubview(aspectControl)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Whether a drag is in progress or a nudged selection is held.
    var hasSelection: Bool { selection != nil }
    var isActivelyDragging: Bool { isDragging }
    var showsFrozenFrame: Bool { frozenImage != nil }

    /// Forgets the selection, the held modifiers and the window frames, so a reused overlay starts
    /// without the previous capture's selection, ratio drag, snap guide or snap targets.
    func resetSelection() {
        clearSelection()
        keys = SelectionKeys()
        snapFrames = []
        configureFreeze(allowed: false, nil)
    }

    func configureFreeze(allowed: Bool, _ freeze: CaptureCoordinator.RegionFreeze?) {
        let image: CGImage?
        let preparing: Bool
        switch freeze {
        case .frozen(let frame):
            image = frame.image
            preparing = false
        case .preparing:
            image = nil
            preparing = true
        case nil:
            image = nil
            preparing = false
        }
        guard allowsFreeze != allowed || isFreezing != preparing || frozenImage !== image else { return }
        if !preparing, image == nil, isFreezing || showsFrozenFrame {
            clearSelection()
        }
        if frozenImage !== image {
            frozenImage = image
            window?.acceptsMouseMovedEvents = image != nil
            if image != nil {
                hasShownFrozenFrame = true
                magnifierPointer = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
            } else {
                magnifierPointer = nil
            }
            updateTrackingAreas()
        }
        allowsFreeze = allowed
        isFreezing = preparing
        setAccessibilityHelp(accessibilityInstructions)
        redraw(everything: true)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let overlayTracking { removeTrackingArea(overlayTracking) }
        var options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .cursorUpdate]
        if frozenImage != nil { options.insert(.mouseMoved) }
        let tracking = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(tracking)
        overlayTracking = tracking
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = eventPoint(from: event)
        if !aspectControl.isHidden, aspectControl.frame.contains(point) {
            NSCursor.arrow.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        redraw(everything: true)
    }

    override func layout() {
        super.layout()
        aspectControl.frame = chip().control
    }

    /// The selection in view points, while dragging or held.
    var selection: Rect<DisplaySpace>? {
        if let held { return held }
        guard let anchor, let corner = drag?.corner else { return nil }
        return Rect(spanning: anchor, corner)
    }

    /// The guides the dragged edges lie on.
    var visibleGuides: [SnapGuide<DisplaySpace>] {
        held == nil && isDragging ? drag?.guides ?? [] : []
    }

    /// Drops this display's selection, as when a drag begins on another display.
    func clearSelection() {
        anchor = nil
        pointer = nil
        drag = nil
        held = nil
        isDragging = false
        pointerLeftDisplay = false
        siblingClampNotice = false
        selectionDidChange()
    }

    // MARK: Input

    private func eventPoint(from event: NSEvent) -> CGPoint {
        if let other = event.window, let own = window, other !== own {
            let screenPoint = other.convertPoint(toScreen: event.locationInWindow)
            return convert(own.convertPoint(fromScreen: screenPoint), from: nil)
        }
        return convert(event.locationInWindow, from: nil)
    }

    override func mouseDown(with event: NSEvent) {
        onSelectionBegan?()
        clearSelection()
        keys = Self.keys(event.modifierFlags)
        let start = RegionPrecision.snappedAnchor(
            localPoint(eventPoint(from: event)), keys: keys, guides: snapGuides())
        anchor = start.corner
        pointer = start.corner
        drag = start
        isDragging = true
        selectionDidChange()
    }

    override func rightMouseDown(with event: NSEvent) {
        if onRightClickReset?() == true { return }
        if isDragging || held != nil {
            clearSelection()
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, held == nil, anchor != nil else { return }
        let raw = eventPoint(from: event)
        if frozenImage != nil { magnifierPointer = raw }
        pointerLeftDisplay = !ScreenChoice.containsInclusive(bounds, raw)
        pointer = localPoint(raw)
        keys = Self.keys(event.modifierFlags)
        resolveDrag()
    }

    override func mouseEntered(with event: NSEvent) {
        onPointerEntered?()
        cursorUpdate(with: event)
        if frozenImage != nil { mouseMoved(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        magnifierPointer = eventPoint(from: event)
        redraw()
    }

    override func mouseExited(with event: NSEvent) {
        if magnifierPointer != nil {
            magnifierPointer = nil
            redraw()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        pointerLeftDisplay = false
        guard held == nil else { return selectionDidChange() }
        let rect = committable
        if isFreezing, let rect {
            held = rect
            selectionDidChange()
            return
        }
        clearSelection()
        guard let rect else { return }
        onCommit?(desktopRect(for: rect), display)
    }

    override func flagsChanged(with event: NSEvent) {
        keys = Self.keys(event.modifierFlags)
        if isDragging, held == nil { resolveDrag() }
    }

    override func keyDown(with event: NSEvent) {
        let bareMods = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if allowsFreeze, bareMods, event.charactersIgnoringModifiers?.lowercased() == "f" {
            if !event.isARepeat { onFreezeToggle?() }
            return
        }
        if bareMods, !event.isARepeat, let key = event.charactersIgnoringModifiers?.lowercased() {
            if key == "s", autoAdjustFrozenSelection() { return }
            if key == "c", copyFrozenColorUnderPointer() { return }
        }
        switch event.keyCode {
        case 53:  // Escape
            onCancel?()
        case 36, 76:  // Return, keypad Enter: the selection, or the whole display without one
            guard !isFreezing else { return }
            if let rect = committable {
                clearSelection()
                onCommit?(desktopRect(for: rect), display)
            } else if selection == nil {
                onCommit?(display.frame, display)
            }
        case 49:  // Space: choose a window instead, unless a selection is in progress
            if allowsWindowSwitch, !isDragging, held == nil { onSwitchToWindow?() }
        case 123...126 where !event.modifierFlags.contains(.command):
            nudge(event)
        default:
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    private func nudge(_ event: NSEvent) {
        guard let rect = committable else { return }
        let direction: NudgeDirection =
            switch event.keyCode {
            case 123: .left
            case 124: .right
            case 125: .down
            default: .up
            }
        held = RegionPrecision.nudged(
            rect, direction, keys: Self.keys(event.modifierFlags), aspect: aspect, within: localBounds,
            minimumSide: RegionSelection.minimumSide)
        selectionDidChange()
    }

    /// Snaps the current frozen selection's four sides to nearby visual UI boundaries (`S` key).
    private func autoAdjustFrozenSelection() -> Bool {
        guard isFrozenActive?() == true, let frozenImage, let rect = committable, bounds.width > 0, bounds.height > 0
        else { return false }
        let scaleX = Double(frozenImage.width) / Double(bounds.width)
        let scaleY = Double(frozenImage.height) / Double(bounds.height)
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return false }
        let pixelRect = PixelRect(
            x: Int((rect.minX * scaleX).rounded()),
            y: Int((rect.minY * scaleY).rounded()),
            width: max(1, Int((rect.width * scaleX).rounded())),
            height: max(1, Int((rect.height * scaleY).rounded())))
        let minSidePx = max(8, Int((RegionSelection.minimumSide * min(scaleX, scaleY)).rounded()))
        guard let snapped = BoundarySnap.tightenedRect(around: pixelRect, in: frozenImage, minimumSide: minSidePx)
        else { return false }
        let snappedDisplay = Rect<DisplaySpace>(
            x: Double(snapped.x) / scaleX,
            y: Double(snapped.y) / scaleY,
            width: Double(snapped.width) / scaleX,
            height: Double(snapped.height) / scaleY)
        held = snappedDisplay
        selectionDidChange()
        return true
    }

    /// Copies the sRGB hex color under the pointer while frozen with no active selection (`C` key).
    private func copyFrozenColorUnderPointer() -> Bool {
        guard isFrozenActive?() == true, let frozenImage, !isDragging, held == nil, let pt = magnifierPointer,
            bounds.contains(pt), bounds.width > 0, bounds.height > 0
        else { return false }
        let px = Int((Double(pt.x) * Double(frozenImage.width) / Double(bounds.width)).rounded(.down))
        let py = Int((Double(pt.y) * Double(frozenImage.height) / Double(bounds.height)).rounded(.down))
        let clampedX = min(max(px, 0), frozenImage.width - 1)
        let clampedY = min(max(py, 0), frozenImage.height - 1)
        guard let color = PixelSampler.color(atX: clampedX, y: clampedY, in: frozenImage) else {
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(color.formatted(.hex), forType: .string)
        onCancel?()
        return true
    }

    @objc private func aspectChosen(_ sender: NSSegmentedControl) {
        let cases = SelectionAspect.allCases
        guard cases.indices.contains(sender.selectedSegment) else { return }
        aspect = cases[sender.selectedSegment]
        onAspectChange?(aspect)
        window?.makeKey()
        window?.makeFirstResponder(self)
    }

    private func resolveDrag() {
        guard let anchor, let pointer else { return }
        drag = RegionPrecision.drag(
            anchor: anchor, pointer: pointer, aspect: aspect, keys: keys, guides: snapGuides(), within: localBounds)
        selectionDidChange()
    }

    private func selectionDidChange() {
        redraw()
        needsLayout = true
    }

    private var committable: Rect<DisplaySpace>? {
        guard let selection, selection.width >= RegionSelection.minimumSide,
            selection.height >= RegionSelection.minimumSide
        else { return nil }
        return selection
    }

    private static func keys(_ flags: NSEvent.ModifierFlags) -> SelectionKeys {
        SelectionKeys(shift: flags.contains(.shift), option: flags.contains(.option), command: flags.contains(.command))
    }

    private static func title(_ aspect: SelectionAspect) -> String {
        switch aspect {
        case .free: String(localized: "Free")
        case .square: "1:1"
        case .fourByThree: "4:3"
        case .sixteenByNine: "16:9"
        case .threeByTwo: "3:2"
        }
    }

    // MARK: Drawing

    /// What a moving pointer changes. The dimmed screen and the instructions stay as they were drawn,
    /// so a move redraws a small part of a display instead of all of it.
    struct MovingParts: Equatable {
        /// Borders, guides and rounded corners reach at most this far out.
        private static let margin: CGFloat = 4

        var selection: CGRect?
        /// The size label, the guides, and the magnifier with its label.
        var others: [CGRect] = []

        /// Everything that looks different from `old`. Two selections look the same where they overlap.
        func changes(from old: MovingParts) -> [CGRect] {
            // At the edge of a display a label can keep its frame while its text changes.
            var areas = old.others + others
            if selection != old.selection {
                let around = (old.selection ?? .null).union(selection ?? .null)
                let same = (old.selection ?? .null).intersection(selection ?? .null)
                    .insetBy(dx: 2 * Self.margin, dy: 2 * Self.margin)
                if same.isEmpty {
                    areas.append(around)
                } else {
                    areas += [
                        CGRect(x: around.minX, y: around.minY, width: around.width, height: same.minY - around.minY),
                        CGRect(x: around.minX, y: same.maxY, width: around.width, height: around.maxY - same.maxY),
                        CGRect(x: around.minX, y: same.minY, width: same.minX - around.minX, height: same.height),
                        CGRect(x: same.maxX, y: same.minY, width: around.maxX - same.maxX, height: same.height),
                    ]
                }
            }
            return areas.map { $0.insetBy(dx: -Self.margin, dy: -Self.margin).integral }
        }
    }

    /// What the accessibility settings choose for the whole overlay.
    private struct Look: Equatable {
        let dimming: CGFloat
        let lineWidth: CGFloat

        static var current: Look {
            let workspace = NSWorkspace.shared
            return Look(
                dimming: workspace.accessibilityDisplayShouldReduceTransparency ? 0.5 : 0.3,
                lineWidth: workspace.accessibilityDisplayShouldIncreaseContrast ? 2 : 1)
        }
    }

    private func redraw(everything: Bool = false) {
        var parts = MovingParts(selection: selection?.cg)
        let chip = chip()
        if isShown(chip) { parts.others.append(chip.background) }
        parts.others += visibleGuides.map {
            switch $0.axis {
            case .vertical: CGRect(x: CGFloat($0.position), y: bounds.minY, width: 0, height: bounds.height)
            case .horizontal: CGRect(x: bounds.minX, y: CGFloat($0.position), width: bounds.width, height: 0)
            }
        }
        if let magnifier = frozenImage.flatMap(magnifier(of:)) {
            parts.others += [magnifier.frame, magnifier.label.background]
        }
        let look = Look.current
        if everything || look != shownLook {
            needsDisplay = true
        } else {
            parts.changes(from: shownParts).forEach(setNeedsDisplay)
        }
        (shownParts, shownLook) = (parts, look)
    }

    override func draw(_ dirtyRect: NSRect) {
        let look = Look.current
        if let frozenImage {
            drawImage(frozenImage, in: bounds)
        } else {
            NSColor.clear.setFill()
            bounds.fill(using: .copy)
        }
        NSColor.black.withAlphaComponent(look.dimming).setFill()
        bounds.fill()

        let lineWidth = look.lineWidth
        if let rect = selection?.cg {
            if let frozenImage {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: rect).addClip()
                drawImage(frozenImage, in: bounds)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                NSColor.clear.setFill()
                rect.fill(using: .copy)
            }
            NSColor.black.setStroke()
            let outer = NSBezierPath(rect: rect.insetBy(dx: -lineWidth, dy: -lineWidth))
            outer.lineWidth = lineWidth
            outer.stroke()
            NSColor.white.setStroke()
            let inner = NSBezierPath(rect: rect)
            inner.lineWidth = lineWidth
            inner.stroke()
        }
        for guide in visibleGuides { drawGuide(guide, lineWidth: lineWidth) }
        drawChip()
        if let frozenImage, let magnifier = magnifier(of: frozenImage) { draw(magnifier, of: frozenImage) }

        var lines = [instructions]
        if let freezeInstruction { lines.append(freezeInstruction) }
        if let notice { lines.insert(notice, at: 0) }
        if pointerLeftDisplay || siblingClampNotice {
            lines.append(String(localized: "A selection stays on the display where it started."))
        }
        draw(label(lines.joined(separator: "\n"), centeredAt: CGPoint(x: bounds.midX, y: bounds.minY + 48)))
    }

    private func drawImage(_ image: CGImage, in destination: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        // Transparent source pixels must never reveal the live desktop behind a frozen panel.
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(destination)
        context.setBlendMode(.normal)
        context.translateBy(x: destination.minX, y: destination.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(origin: .zero, size: destination.size))
        context.restoreGState()
    }

    /// The pixels around the pointer of a frozen display, enlarged.
    private struct Magnifier {
        static let zoom: CGFloat = 6
        /// The part of the image it shows, and the pixel under the pointer.
        var source: CGRect
        var pixel: CGPoint
        var frame: CGRect
        var label: Label
    }

    private func magnifier(of image: CGImage) -> Magnifier? {
        guard let pointer = magnifierPointer, bounds.contains(pointer) else { return nil }
        let side = min(15, image.width, image.height)
        let sourceX = min(image.width - 1, Int((pointer.x - bounds.minX) * Double(image.width) / bounds.width))
        let sourceY = min(image.height - 1, Int((pointer.y - bounds.minY) * Double(image.height) / bounds.height))
        let left = max(0, min(sourceX - side / 2, image.width - side))
        let top = max(0, min(sourceY - side / 2, image.height - side))

        let size = CGFloat(side) * Magnifier.zoom
        let margin: CGFloat = 5
        let offset: CGFloat = 20
        let candidate = pointer.x + offset + size <= bounds.maxX ? pointer.x + offset : pointer.x - offset - size
        let frame = CGRect(
            x: max(bounds.minX + margin, min(candidate, bounds.maxX - size - margin)),
            y: max(bounds.minY + margin, min(pointer.y + offset, bounds.maxY - size - margin)),
            width: size, height: size)
        let below = frame.maxY + 9
        let labelY = below + 22 <= bounds.maxY ? below : frame.minY - 25
        return Magnifier(
            source: CGRect(x: left, y: top, width: side, height: side), pixel: CGPoint(x: sourceX, y: sourceY),
            frame: frame,
            label: label(
                String(localized: "x: \(sourceX) px, y: \(sourceY) px"), centeredAt: CGPoint(x: frame.midX, y: labelY)))
    }

    private func draw(_ magnifier: Magnifier, of image: CGImage) {
        guard let patch = image.cropping(to: magnifier.source) else { return }
        let (frame, zoom) = (magnifier.frame, Magnifier.zoom)
        drawImage(patch, in: frame)
        let sample = CGRect(
            x: frame.minX + (magnifier.pixel.x - magnifier.source.minX) * zoom,
            y: frame.minY + (magnifier.pixel.y - magnifier.source.minY) * zoom, width: zoom, height: zoom)
        NSColor.black.setStroke()
        NSBezierPath(rect: frame.insetBy(dx: -2, dy: -2)).stroke()
        NSBezierPath(rect: sample.insetBy(dx: -1, dy: -1)).stroke()
        NSColor.white.setStroke()
        NSBezierPath(rect: frame.insetBy(dx: -1, dy: -1)).stroke()
        NSBezierPath(rect: sample).stroke()
        draw(magnifier.label)
    }

    /// A white line on a black keyline across the display, like the selection's own border.
    private func drawGuide(_ guide: SnapGuide<DisplaySpace>, lineWidth: CGFloat) {
        let path = NSBezierPath()
        let position = CGFloat(guide.position)
        switch guide.axis {
        case .vertical:
            path.move(to: CGPoint(x: position, y: bounds.minY))
            path.line(to: CGPoint(x: position, y: bounds.maxY))
        case .horizontal:
            path.move(to: CGPoint(x: bounds.minX, y: position))
            path.line(to: CGPoint(x: bounds.maxX, y: position))
        }
        NSColor.black.setStroke()
        path.lineWidth = lineWidth * 3
        path.stroke()
        NSColor.white.setStroke()
        path.lineWidth = lineWidth
        path.stroke()
    }

    private static let labelAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium),
        .foregroundColor: NSColor.white,
    ]

    private struct Chip {
        var background: CGRect
        var text: NSAttributedString?
        var textOrigin: CGPoint
        var control: CGRect
    }

    /// The size label with the aspect control when offered: under the selection's bottom-right corner, or at
    /// the bottom of the display before there is a selection.
    private func chip() -> Chip {
        let control = offersAspect ? aspectControl.intrinsicContentSize : .zero
        let text = selection.map { rect in
            let size = RegionSelection.pixelSize(of: desktopRect(for: rect), on: display)
            return NSAttributedString(
                string: String(localized: "\(size.width) × \(size.height) px"), attributes: Self.labelAttributes)
        }
        let textSize = text?.size() ?? .zero
        let gap = text == nil || !offersAspect ? 0 : DesignTokens.Space.s
        let content = CGSize(width: textSize.width + gap + control.width, height: max(textSize.height, control.height))
        let padding = CGSize(width: DesignTokens.Space.s, height: DesignTokens.Space.xs)
        var origin =
            selection.map {
                CGPoint(x: $0.cg.maxX - 4 - content.width, y: $0.cg.maxY + 6 + padding.height)
            }
            ?? CGPoint(x: bounds.midX - content.width / 2, y: bounds.maxY - 48 - content.height)
        // Keep the chip, with its background, fully inside the display.
        let insetX = 12 + padding.width, insetY = 12 + padding.height
        origin.x = min(max(origin.x, bounds.minX + insetX), bounds.maxX - content.width - insetX)
        origin.y = min(max(origin.y, bounds.minY + insetY), bounds.maxY - content.height - insetY)
        return Chip(
            background: CGRect(origin: origin, size: content).insetBy(dx: -padding.width, dy: -padding.height),
            text: text, textOrigin: CGPoint(x: origin.x, y: origin.y + (content.height - textSize.height) / 2),
            control: CGRect(
                x: origin.x + textSize.width + gap, y: origin.y + (content.height - control.height) / 2,
                width: control.width, height: control.height))
    }

    private func isShown(_ chip: Chip) -> Bool { chip.text != nil || offersAspect }

    private func drawChip() {
        let chip = chip()
        guard isShown(chip) else { return }
        NSColor.black.withAlphaComponent(0.75).setFill()
        let radius = DesignTokens.Radius.control
        NSBezierPath(roundedRect: chip.background, xRadius: radius, yRadius: radius).fill()
        chip.text?.draw(at: chip.textOrigin)
    }

    private struct Label {
        var text: NSAttributedString
        var frame: CGRect
        var background: CGRect { frame.insetBy(dx: -8, dy: -5) }
    }

    /// `text` under `point`, fully inside the display with its background.
    private func label(_ text: String, centeredAt point: CGPoint) -> Label {
        let string = NSAttributedString(string: text, attributes: Self.labelAttributes)
        let size = string.boundingRect(
            with: CGSize(width: min(bounds.width - 40, 640), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin]
        ).size
        let margin: CGFloat = 12
        let origin = CGPoint(
            x: min(max(point.x - size.width / 2, bounds.minX + margin), bounds.maxX - size.width - margin),
            y: min(max(point.y, bounds.minY + margin), bounds.maxY - size.height - margin))
        return Label(text: string, frame: CGRect(origin: origin, size: size))
    }

    private func draw(_ label: Label) {
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: label.background, xRadius: 6, yRadius: 6).fill()
        label.text.draw(with: label.frame, options: [.usesLineFragmentOrigin])
    }

    // MARK: Geometry

    /// The view's own points, which cover exactly this display.
    private var localBounds: Rect<DisplaySpace> {
        Rect(x: 0, y: 0, width: bounds.width, height: bounds.height)
    }

    private func localPoint(_ point: CGPoint) -> Point<DisplaySpace> {
        Point(x: min(max(point.x, bounds.minX), bounds.maxX), y: min(max(point.y, bounds.minY), bounds.maxY))
    }

    /// Desktop points per view point; 1 while the window covers exactly this display.
    private var scale: (x: Double, y: Double) {
        (
            bounds.width > 0 ? display.frame.width / bounds.width : 1,
            bounds.height > 0 ? display.frame.height / bounds.height : 1
        )
    }

    /// The display's edges and every listed window frame, in view points.
    private func snapGuides() -> [SnapGuide<DisplaySpace>] {
        let scale = scale
        let frames = snapFrames.map { frame in
            Rect<DisplaySpace>(
                x: (frame.minX - display.frame.minX) / scale.x, y: (frame.minY - display.frame.minY) / scale.y,
                width: frame.width / scale.x, height: frame.height / scale.y)
        }
        return RegionPrecision.guides(within: localBounds, frames: frames)
    }

    /// View points (flipped, top-left) → desktop points.
    private func desktopRect(for rect: Rect<DisplaySpace>) -> Rect<DesktopSpace> {
        let scale = scale
        return Rect(
            x: display.frame.minX + rect.minX * scale.x, y: display.frame.minY + rect.minY * scale.y,
            width: rect.width * scale.x, height: rect.height * scale.y)
    }

    private var instructions: String {
        allowsWindowSwitch
            ? String(
                localized:
                    "Drag to select an area, or press Space to choose a window. Press Return to capture the whole display or Escape to cancel."
            )
            : String(
                localized:
                    "Drag to select an area. Press Return to capture the whole display or Escape to cancel.")
    }

    private var accessibilityInstructions: String {
        [notice, instructions, freezeInstruction].compactMap { $0 }.joined(separator: "\n")
    }

    private var freezeInstruction: String? {
        guard allowsFreeze else { return nil }
        if isFreezing { return String(localized: "Freezing the display… Press F to return to live selection.") }
        if frozenImage != nil { return String(localized: "Display frozen. Press F to return to live selection.") }
        return String(localized: "Press F to freeze this display and use the magnifier.")
    }
}

/// A click on another display's overlay picks a ratio at once, without first making it key.
private final class AspectControl: NSSegmentedControl {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
