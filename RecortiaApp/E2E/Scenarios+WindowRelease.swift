#if DEBUG
    import AppKit
    import Domain
    import Features
    import MacPlatform

    /// Verifies that closed editors, pins, Settings, Onboarding, and Library windows release
    /// their AppKit/SwiftUI graphs and cached memory instead of leaking forever.
    @MainActor
    enum WindowReleaseScenarios {
        private final class Refs {
            weak var controller: EditorWindowController?
            weak var window: NSWindow?
            weak var model: EditorModel?
            weak var content: NSViewController?
            var state: String {
                "controller \(controller == nil ? "gone" : "ALIVE"), window \(window == nil ? "gone" : "ALIVE"), "
                    + "model \(model == nil ? "gone" : "ALIVE"), content \(content == nil ? "gone" : "ALIVE")"
            }
        }

        private enum EditorAction { case none, select, panes, menu }

        static func windowRelease(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            // 1. Editors across plain, selection+undo, focus-mode pane toggle, and menu update.
            for (label, action) in [
                ("plain", EditorAction.none), ("selected", .select), ("panes", .panes), ("menu", .menu),
            ] {
                let manager = EditorWindowManager()
                var refs: [Refs] = []
                for index in 0..<3 {
                    refs.append(try await openAndCloseEditor(manager, harness, context, action, index))
                }
                _ = await E2EWait.until(timeout: .seconds(10)) {
                    refs.allSatisfy {
                        $0.controller == nil && $0.window == nil && $0.model == nil && $0.content == nil
                    }
                }
                for (index, ref) in refs.enumerated() {
                    let released =
                        ref.controller == nil && ref.window == nil && ref.model == nil && ref.content == nil
                    context.check("\(label) editor \(index) is released", released, ref.state)
                }
            }

            // 2. PinPanel constructed without ordering front (mirrors PinLayeringScenarios safety rule).
            weak var pinPanelRef: PinPanel?
            do {
                let pins = harness.features.pins
                let pinID = try pins.add(harness.desktop, source: nil, displayScale: 2)
                let panel = PinPanel(pinID: pinID, model: pins)
                pinPanelRef = panel
                panel.close()
                pins.close(pinID)
            }
            _ = await E2EWait.until(timeout: .seconds(2)) { pinPanelRef == nil }
            context.check(
                "closed pin panel is released", pinPanelRef == nil, "pinPanel \(pinPanelRef == nil ? "gone" : "ALIVE")")

            // 3. SettingsWindowController releases its closed NSWindow and tab hierarchy.
            let settingsController = SettingsWindowController(model: harness.app)
            settingsController.show()
            weak var settingsWindowRef: NSWindow?
            do {
                let settingsWindow = try context.unwrap(
                    "settings window is visible",
                    NSApp.windows.first { $0.toolbarStyle == .preference && $0.isVisible })
                settingsWindowRef = settingsWindow
                // Wait a turn so SwiftUI toolbar/tab views materialize.
                try? await Task.sleep(for: .milliseconds(250))
                settingsWindow.close()
            }
            let settingsReleased = await E2EWait.until(timeout: .seconds(2)) { settingsWindowRef == nil }
            withExtendedLifetime(settingsController) {}
            context.check(
                "closed settings window is released", settingsReleased && settingsWindowRef == nil,
                "settingsWindow \(settingsWindowRef == nil ? "gone" : "ALIVE")")

            // 4. OnboardingWindowController releases its window when closed via window.close().
            let onboardingController = OnboardingWindowController()
            onboardingController.show(onboarding: harness.app.onboarding, shortcutStatus: harness.app.shortcutStatus)
            weak var onboardingWindowRef: NSWindow?
            do {
                let onboardingWindow = try context.unwrap(
                    "onboarding window is visible",
                    NSApp.windows.first { $0.identifier?.rawValue == "recortia.onboarding" && $0.isVisible })
                onboardingWindowRef = onboardingWindow
                try? await Task.sleep(for: .milliseconds(250))
                onboardingWindow.close()
            }
            let onboardingReleased = await E2EWait.until(timeout: .seconds(2)) { onboardingWindowRef == nil }
            withExtendedLifetime(onboardingController) {}
            context.check(
                "closed onboarding window is released", onboardingReleased && onboardingWindowRef == nil,
                "onboardingWindow \(onboardingWindowRef == nil ? "gone" : "ALIVE")")

            // 5. ScrollUIController review window releases its hosted content when closed.
            let scrollController = ScrollUIController(model: harness.features.scroll, displays: { [] })
            weak var reviewWindowRef: NSWindow?
            do {
                let review = scrollController.makeReviewWindow()
                reviewWindowRef = review
                try? await Task.sleep(for: .milliseconds(150))
                review.close()
            }
            let reviewReleased = await E2EWait.until(timeout: .seconds(2)) { reviewWindowRef == nil }
            withExtendedLifetime(scrollController) {}
            context.check(
                "closed scroll review window is released", reviewReleased && reviewWindowRef == nil,
                "reviewWindow \(reviewWindowRef == nil ? "gone" : "ALIVE")")

            // 6. LibraryWindowController drops cached thumbnails and hosted SwiftUI graph on close.
            let libRoot = harness.output.workDirectory.appending(
                path: "library-release-e2e", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: libRoot) }
            let sample = try E2EDrawing.image(size: CGSize(width: 400, height: 240), scale: 1) { rect in
                NSColor.systemTeal.setFill()
                rect.fill()
            }
            try E2EDrawing.png(sample).write(to: libRoot.appending(path: "sample.png"))
            let libraryModel = LibraryModel()
            let libraryController = LibraryWindowController(
                model: libraryModel, onChooseFolder: {}, onOpenInEditor: { _ in }, onRevealInFinder: { _ in })
            libraryController.present(rootURL: libRoot)
            let libraryWindow = try context.unwrap("library window", libraryController.window)
            try context.require(
                "library scanned sample item", await E2EWait.until { libraryModel.items.count == 1 })
            var loadedThumbWasNonNil = false
            do {
                let loadedThumb = await libraryModel.loadThumbnail(for: libraryModel.items[0], in: libRoot)
                loadedThumbWasNonNil = loadedThumb != nil
            }
            context.check(
                "library cached thumbnail before close",
                loadedThumbWasNonNil && libraryModel.cachedThumbnailCount == 1)
            weak let libraryHostRef = libraryWindow.contentViewController
            try context.require("library hosted view controller exists", libraryHostRef != nil)
            try? await Task.sleep(for: .milliseconds(200))
            libraryWindow.close()
            let hostReleased = await E2EWait.until(timeout: .seconds(2)) { libraryHostRef == nil }
            withExtendedLifetime(libraryController) {}
            context.check(
                "closing library releases hosted view, clears thumbnails, and keeps rows",
                hostReleased && libraryHostRef == nil && libraryModel.cachedThumbnailCount == 0
                    && libraryModel.items.count == 1,
                "host=\(libraryHostRef == nil ? "gone" : "ALIVE"), cached=\(libraryModel.cachedThumbnailCount), "
                    + "items=\(libraryModel.items.count)")
        }

        @inline(never)
        private static func openAndCloseEditor(
            _ manager: EditorWindowManager, _ harness: E2EHarness, _ context: ScenarioContext,
            _ action: EditorAction, _ index: Int
        ) async throws -> Refs {
            let captured = try await E2EActions.captureRegion(
                harness, CGRect(x: 200 + index * 10, y: 160, width: 400, height: 300), context)
            let refs = Refs()
            let model = manager.open(captured.model.session, environment: captured.model.environment)
            let window = try context.unwrap("window", manager.window(for: model))
            refs.model = model
            refs.window = window
            refs.controller = window.windowController as? EditorWindowController
            refs.content = window.contentViewController
            try context.require("the editor shows its toolbar", await E2EWait.until { window.toolbar != nil })
            try? await Task.sleep(for: .milliseconds(450))
            switch action {
            case .none: break
            case .select:
                E2EActions.drag(model, .arrow, from: E2EActions.point(50, 50), to: E2EActions.point(200, 200))
                try? await Task.sleep(for: .milliseconds(200))
                model.undo()
            case .panes:
                refs.controller?.toggleFocusMode()
                try? await Task.sleep(for: .milliseconds(300))
                refs.controller?.toggleFocusMode()
                try? await Task.sleep(for: .milliseconds(300))
            case .menu:
                NSApp.mainMenu?.items.forEach { $0.submenu?.update() }
            }
            window.close()
            captured.window?.close()
            return refs
        }
    }
#endif
