#if DEBUG
    import AppKit
    import Domain
    import Features
    import Imaging
    import MacPlatform
    import RecortiaFixtures

    /// Scenario building blocks that go through the real app paths: the menu command, the capture
    /// coordinator, the editor model's pointer gestures, and the export coordinator.
    @MainActor
    enum E2EActions {
        static func point(_ x: Double, _ y: Double) -> Point<DocumentSpace> { Point(x: x, y: y) }

        static func desktopRect(_ rect: CGRect) -> Rect<DesktopSpace> {
            Rect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
        }

        /// Capture Region from the menu command, committed the way the overlay commits a drag.
        static func captureRegion(_ harness: E2EHarness, _ rect: CGRect, _ context: ScenarioContext) async throws
            -> EditorWindowController
        {
            let coordinator = harness.features.capture
            let before = harness.editors.controllers.count
            harness.app.perform(.captureRegion)
            try context.require(
                "Capture Region starts selecting", coordinator.state == .selecting, "\(coordinator.state)")
            try context.require(
                "committing the region is accepted",
                coordinator.commitRegionNow(desktopRect(rect), on: harness.capture.display))
            return try await waitForNewEditor(harness, after: before, context)
        }

        static func waitForNewEditor(_ harness: E2EHarness, after count: Int, _ context: ScenarioContext) async throws
            -> EditorWindowController
        {
            let opened = await E2EWait.until { harness.editors.controllers.count > count }
            try context.require("an editor window opened", opened, "editors: \(harness.editors.controllers.count)")
            let controller = try context.unwrap("editor controller", harness.editors.controllers.last)
            try await harness.editors.waitForBase(controller.model)
            return controller
        }

        /// One pointer gesture (down, a few drags, up) with `tool`: one undo step in the model.
        static func drag(
            _ model: EditorModel, _ tool: EditorTool, from start: Point<DocumentSpace>, to end: Point<DocumentSpace>,
            via path: [Point<DocumentSpace>] = []
        ) {
            model.selectTool(tool)
            model.pointerDown(at: start)
            let steps = path.isEmpty ? interpolate(start, end, count: 6) : path
            for p in steps { model.pointerDragged(to: p) }
            model.pointerUp(at: end)
        }

        static func click(_ model: EditorModel, _ tool: EditorTool, at p: Point<DocumentSpace>) {
            model.selectTool(tool)
            model.pointerDown(at: p)
            model.pointerUp(at: p)
        }

        static func interpolate(_ a: Point<DocumentSpace>, _ b: Point<DocumentSpace>, count: Int)
            -> [Point<DocumentSpace>]
        {
            (1...count).map { i in
                let t = Double(i) / Double(count)
                return Point(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
        }

        /// Renders the editor window's frame view, toolbar included, after the preview and SwiftUI
        /// have settled.
        static func snapshotEditor(
            _ controller: EditorWindowController, _ context: ScenarioContext, shot: String? = nil
        ) async {
            _ = await E2EWait.until(timeout: .seconds(10)) { controller.model.isBaseCurrent }
            if controller.model.showsOutputPreview {
                _ = await E2EWait.until(timeout: .seconds(10)) { controller.model.isOutputPreviewCurrent }
            }
            guard let root = controller.contentRoot else {
                context.check("editor has content to render", false)
                return
            }
            await E2ESnapshot.settle(root, for: .milliseconds(150))
            // The window was resized after the editor fitted its first layout; fit what is shown now.
            let model = controller.model
            let document = model.document
            let shown = model.showsOutputPreview ? document.framedRect(exportScale: 1) : document.canvasRect
            model.setViewport(
                .fitting(
                    shown, in: model.viewportSize, bottomInset: model.fitBottomInset,
                    maxZoom: 1 / max(model.backingScale, 0.5)))
            controller.canvasView?.needsDisplay = true
            await E2ESnapshot.settle(root, for: .milliseconds(350))
            context.snapshot(root, shot: shot)
        }

        /// After an editor screenshot: the same editor in dark as `<shot>-dark` (or `<scenario>-dark`),
        /// with the chrome control in both appearances. The canvas view is user content and is
        /// masked out above the floating status strip; the toolbar, sidebar, inspector and the
        /// status pills over the canvas's bottom edge are the chrome.
        static func darkEditor(
            _ controller: EditorWindowController, _ context: ScenarioContext, shot: String?, surface: String
        ) async {
            guard let window = controller.window, let root = controller.contentRoot else {
                context.check("\(surface): editor has content to render dark", false)
                return
            }
            guard let canvas = controller.canvasView else {
                context.check("\(surface): the canvas view is found to mask it", false)
                return
            }
            // The document is fitted above the strip, so only chrome is drawn in it.
            var content = root.convert(canvas.bounds, from: canvas)
            if !root.isFlipped { content.origin.y = root.bounds.height - content.maxY }
            content.size.height = max(0, content.height - EditorStatusBar.reservedHeight)
            await context.darkCompanion(
                root, in: window, shot: shot, surface: surface, areas: [content], settle: .milliseconds(350))
        }

        /// Scrolls the inspector (the rightmost scroll view) so `fraction` of it is above the fold.
        static func scrollInspector(_ controller: EditorWindowController, to fraction: Double) async {
            guard let root = controller.contentRoot else { return }
            let scrollViews = EditorWindowController.all(NSScrollView.self, in: root)
            let inspector = scrollViews.max { a, b in
                a.convert(a.bounds, to: root).minX < b.convert(b.bounds, to: root).minX
            }
            guard let inspector, let document = inspector.documentView else { return }
            await E2ESnapshot.settle(root, for: .milliseconds(150))
            let maxY = max(0, document.frame.height - inspector.contentView.bounds.height)
            let y = document.isFlipped ? maxY * fraction : maxY * (1 - fraction)
            inspector.contentView.scroll(to: NSPoint(x: 0, y: y))
            inspector.reflectScrolledClipView(inspector.contentView)
        }

        static func export(_ controller: EditorWindowController, _ request: EditorExportRequest) async -> ExportOutcome
        {
            await controller.model.export(request)
        }

        /// What the editing canvas draws for the document, at one document pixel per pixel, through
        /// the canvas's own renderer.
        static func canvasPixels(_ model: EditorModel, _ context: ScenarioContext) throws -> DecodedPixels {
            let width = Int(model.document.canvasSize.width), height = Int(model.document.canvasSize.height)
            let space = try context.unwrap("sRGB", CGColorSpace(name: CGColorSpace.sRGB))
            let bitmap = try context.unwrap(
                "canvas bitmap",
                CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            // Document space has a top-left origin, as on the canvas.
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: 1, y: -1)
            try EditorCanvasRenderer.draw(
                model.document, base: model.baseImage, calloutBase: model.calloutBaseImage, in: bitmap)
            let image = try context.unwrap("canvas image", bitmap.makeImage())
            return try ContainerInspector.pixels(of: image)
        }

        /// A manual Copy Image of `editor`, decoded from the pasteboard.
        static func copiedPixels(
            _ editor: EditorWindowController, _ harness: E2EHarness, _ context: ScenarioContext, _ name: String
        ) async throws -> DecodedPixels {
            let outcome = await editor.model.export(.copy)
            try context.require("Copy of \(name) succeeds", outcome == .copied, "\(outcome)")
            let data = try context.unwrap(
                "\(name) PNG on the pasteboard", harness.clipboard.pasteboard.data(forType: .png))
            return try E2EActions.decode(data, name, context)
        }

        static func decode(_ data: Data, _ name: String, _ context: ScenarioContext) throws -> DecodedPixels {
            do {
                return try ContainerInspector.decodePixels(data)
            } catch {
                try context.require("\(name) decodes", false, "\(error)")
                throw E2EAbort("unreachable")
            }
        }

        static func pixels(of image: CGImage, _ name: String, _ context: ScenarioContext) throws -> DecodedPixels {
            do {
                return try ContainerInspector.pixels(of: image)
            } catch {
                try context.require("\(name) has readable pixels", false, "\(error)")
                throw E2EAbort("unreachable")
            }
        }

        static func color(_ rgba: RGBA) -> ChartFixture.Color { ChartFixture.Color(rgba.r, rgba.g, rgba.b, rgba.a) }

        /// Largest per-channel difference between two colors.
        static func distance(_ a: ChartFixture.Color, _ b: ChartFixture.Color) -> Int {
            max(abs(Int(a.r) - Int(b.r)), abs(Int(a.g) - Int(b.g)), abs(Int(a.b) - Int(b.b)), abs(Int(a.a) - Int(b.a)))
        }

        /// The store's size once it has stopped changing (releases are asynchronous).
        static func settledCount(of store: ImageStore) async -> Int {
            var last = await store.count
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                let now = await store.count
                if now == last { return now }
                last = now
            }
            return last
        }

        static func waitForCount(in store: ImageStore, expected: Int) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(10)
            while await store.count != expected {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        static func keyEvent(
            _ type: NSEvent.EventType = .keyDown, keyCode: UInt16, characters: String,
            ignoringModifiers: String? = nil, modifiers: NSEvent.ModifierFlags = [],
            timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime, windowNumber: Int
        ) throws -> NSEvent {
            guard
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers, timestamp: timestamp,
                    windowNumber: windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: ignoringModifiers ?? characters, isARepeat: false, keyCode: keyCode)
            else { throw E2EAbort("could not synthesize key event (\(keyCode))") }
            return event
        }

        static func postKey(
            characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow
        ) throws {
            let now = ProcessInfo.processInfo.systemUptime
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.postEvent(
                    try keyEvent(
                        type, keyCode: keyCode, characters: characters, modifiers: modifiers, timestamp: now,
                        windowNumber: window.windowNumber),
                    atStart: false)
            }
        }

        static func mouseEvent(
            _ type: NSEvent.EventType, at point: CGPoint, in view: NSView, modifiers: NSEvent.ModifierFlags = []
        ) throws -> NSEvent {
            let location = view.convert(point, to: nil)
            guard let window = view.window,
                let event = NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { throw E2EAbort("could not synthesize \(type) event") }
            return event
        }

        /// Pixels in `rect` that are not the black mask fill.
        static func uncovered(_ rect: PixelRect, in pixels: DecodedPixels) -> Int {
            var count = 0
            for y in max(0, rect.y)..<min(pixels.height, rect.maxY) {
                for x in max(0, rect.x)..<min(pixels.width, rect.maxX) {
                    let p = pixels.pixel(x: x, y: y)
                    if max(p.r, p.g, p.b) > 30 { count += 1 }
                }
            }
            return count
        }
    }

    extension CaptureCoordinator {
        /// Commits a region for the capture that runs now; the app's own windows name theirs.
        @discardableResult
        func commitRegionNow(_ rect: Rect<DesktopSpace>, on display: DisplayInfo) -> Bool {
            commitRegion(rect, on: display, for: requestID)
        }
    }
#endif
