#if DEBUG
    import AppKit
    import Features

    /// UX-02 / ADR-007: Recortia is accessory while it has no switchable window and regular while it
    /// has one, so ⌘Tab, the Dock and window switchers reach its windows. Every window here is parked
    /// offscreen and transparent; the physical AltTab and fullscreen-Space checks stay manual.
    @MainActor
    enum PresenceScenarios {
        static func windowPresence(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let presence = AppPresence.shared
            harness.reset()
            try context.require(
                "with no window Recortia is accessory (no Dock icon)",
                await E2EWait.until(timeout: .seconds(3)) { NSApp.activationPolicy() == .accessory },
                policy())

            // A titled window as presenting code shows it (Settings, onboarding, About). Hosting
            // windows such as Settings recurse in layout when ordered offscreen in this process, so
            // the rule is exercised on plain windows and the real editor; the installed app covers
            // Settings itself.
            let settings = plainWindow()
            show(settings, presence)
            context.check(
                "presenting a window makes Recortia regular at once", NSApp.activationPolicy() == .regular, policy())
            checkAppMenu(context)

            // One window replacing another in the same turn never demotes.
            let demotionsBefore = presence.demotions
            let replacement = plainWindow()
            settings.close()
            show(replacement, presence)
            try? await Task.sleep(for: .milliseconds(200))
            context.check(
                "closing one window while another opens keeps Recortia regular",
                NSApp.activationPolicy() == .regular && presence.demotions == demotionsBefore,
                "\(policy()), demotions \(presence.demotions - demotionsBefore)")
            try checkPinWindow(harness, context)
            replacement.close()
            context.check(
                "closing the last window returns Recortia to accessory",
                await E2EWait.until(timeout: .seconds(3)) { NSApp.activationPolicy() == .accessory }, policy())
            context.check("that return is one demotion", presence.demotions == demotionsBefore + 1)

            let portuguese = context.output.language == "pt-BR"
            do {
                let capturedAt = Date.now.addingTimeInterval(-3_600)
                harness.capture.fixedCaptureDate = capturedAt
                defer { harness.capture.fixedCaptureDate = nil }
                let captured = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
                let captureWindow = try context.unwrap("the capture has a window", captured.window)
                let captureLabel = portuguese ? "Captura" : "Capture"
                let captureTime = capturedAt.formatted(.dateTime.hour().minute())
                context.check(
                    "the capture title uses its capture time", captureWindow.title == "\(captureLabel) \(captureTime)")
                context.check("the capture title has no slash", !captureWindow.title.contains("/"))

                harness.importInput.pastedImage = try E2EDrawing.png(harness.desktop)
                defer { harness.importInput.pastedImage = nil }
                let beforePaste = Date.now
                let previousCount = harness.editors.controllers.count
                harness.app.perform(.pasteImage)
                let pasted = try await E2EActions.waitForNewEditor(harness, after: previousCount, context)
                let pastedWindow = try context.unwrap("the pasted image has a window", pasted.window)
                let pasteLabel = portuguese ? "Imagem colada" : "Pasted Image"
                let pasteTitles = [beforePaste, Date.now].map {
                    "\(pasteLabel) \($0.formatted(.dateTime.hour().minute()))"
                }
                context.check("the pasted image title uses its opening time", pasteTitles.contains(pastedWindow.title))
                context.check("the pasted image title has no slash", !pastedWindow.title.contains("/"))
            }
            harness.editors.closeAll()

            // An editor: minimizing, capture suspension and Hide keep Recortia regular.
            let controller = try await harness.openImported(harness.desktop, name: "presence.png")
            let editor = try context.unwrap("the editor has a window", controller.window)
            context.check("the imported image title is its filename with extension", editor.title == "presence.png")
            context.check("the imported image title has no slash", !editor.title.contains("/"))
            editor.ignoresMouseEvents = true
            show(editor, presence)
            context.check("an open editor makes Recortia regular", NSApp.activationPolicy() == .regular, policy())

            let held = presence.demotions
            harness.app.perform(.captureRegion)
            try context.require("capture hides the editor", !editor.isVisible)
            try? await Task.sleep(for: .milliseconds(200))
            context.check(
                "a capture that hides the editor keeps Recortia regular",
                NSApp.activationPolicy() == .regular && presence.demotions == held, policy())
            harness.features.capture.cancel()
            try context.require("cancel restores the editor", await E2EWait.until { editor.isVisible })

            NSApp.hide(nil)
            try? await Task.sleep(for: .milliseconds(200))
            context.check(
                "hiding Recortia keeps it regular", NSApp.activationPolicy() == .regular && presence.demotions == held,
                policy())
            NSApp.unhideWithoutActivation()
            _ = await E2EWait.until { editor.isVisible }

            editor.miniaturize(nil)
            try context.require(
                "the editor minimizes", await E2EWait.until(timeout: .seconds(5)) { editor.isMiniaturized })
            try? await Task.sleep(for: .milliseconds(200))
            context.check(
                "a minimized editor keeps Recortia regular",
                NSApp.activationPolicy() == .regular && presence.demotions == held, policy())
            context.check("the minimized editor is what a Dock click restores", presence.minimizedWindow === editor)
            harness.app.handleReopen(hasVisibleWindows: false)
            context.check(
                "a Dock click restores the minimized editor instead of opening Settings",
                await E2EWait.until(timeout: .seconds(5)) { !editor.isMiniaturized })

            // Dock menu exposes sanitized localized labels (never raw imported file basenames).
            let editorDockTitles = StatusBarController.makeDockMenu(for: harness.app).items.map(\.title)
            context.check(
                "Dock menu shows sanitized localized Editor label without leaking imported filename",
                editorDockTitles.contains(String(localized: "Editor")) && !editorDockTitles.contains("presence.png"),
                editorDockTitles.joined(separator: ", "))

            editor.close()
            context.check(
                "closing the editor returns Recortia to accessory",
                await E2EWait.until(timeout: .seconds(3)) { NSApp.activationPolicy() == .accessory }, policy())

            // Close All Windows closes ordinary windows + pins, leaves Recortia alive in the menu
            // bar, and Dock menu lists switchable windows with sanitized labels while open.
            let winA = plainWindow()
            winA.title = "Sensitive Secret Name.png"
            let winB = plainWindow()
            winB.title = "Another Secret.png"
            winB.collectionBehavior = SpacePolicy.joinsAllSpaces
            show(winA, presence)
            show(winB, presence)
            StatusBarController.activateFromDock(winB)
            context.check(
                "activating an all-Spaces window from the Dock menu preserves its all-Spaces policy",
                winB.collectionBehavior.isSuperset(of: SpacePolicy.joinsAllSpaces)
                    && !winB.collectionBehavior.contains(.moveToActiveSpace),
                "raw=\(winB.collectionBehavior.rawValue)")
            context.check(
                "Close All Windows is enabled while switchable windows are open",
                harness.app.isEnabled(.closeAllWindows))
            let dockMenu = StatusBarController.makeDockMenu(for: harness.app)
            let dockTitles = dockMenu.items.map(\.title)
            context.check(
                "Dock menu lists numbered sanitized labels and never raw window titles",
                dockTitles.contains("\(String(localized: "Recortia")) 1")
                    && dockTitles.contains("\(String(localized: "Recortia")) 2")
                    && !dockTitles.contains("Sensitive Secret Name.png"),
                dockTitles.joined(separator: ", "))
            let terminationsBeforeCloseAll = harness.terminations.count
            harness.app.perform(.closeAllWindows)
            context.check(
                "Close All Windows closes every switchable window and returns to accessory without quitting",
                await E2EWait.until(timeout: .seconds(3)) {
                    !winA.isVisible && !winB.isVisible && NSApp.activationPolicy() == .accessory
                } && harness.terminations.count == terminationsBeforeCloseAll,
                policy())

            // Exercise real StatusBarController visibility sync & rapid toggle race immunity.
            let originalShows = harness.settings.preferences.showsMenuBarIconChoice
            let originalExplained = harness.settings.preferences.hasExplainedHiddenMenuBarIcon
            defer {
                harness.settings.update {
                    $0.showsMenuBarIconChoice = originalShows
                    $0.hasExplainedHiddenMenuBarIcon = originalExplained
                }
            }
            harness.settings.update { $0.showsMenuBarIcon = true }
            let statusBar = StatusBarController(model: harness.app)
            defer { statusBar.invalidate() }
            context.check("StatusBarController starts visible when showsMenuBarIcon is on", statusBar.isItemVisible)
            harness.settings.update { $0.showsMenuBarIcon = false }
            harness.settings.update { $0.showsMenuBarIcon = true }
            harness.settings.update { $0.showsMenuBarIcon = false }
            context.check(
                "rapid showsMenuBarIcon toggles settle deterministically without KVO overwrite",
                await E2EWait.until(timeout: .seconds(2)) {
                    !statusBar.isItemVisible && !harness.settings.preferences.showsMenuBarIcon
                })
            harness.reset()
        }

        /// The real pin panel, constructed only: a hosting panel ordered offscreen in this process
        /// can recurse in layout (the `pins` scenario orders it in a child-process probe). It is
        /// released before its pin closes, as `PinsUIController` does.
        private static func checkPinWindow(_ harness: E2EHarness, _ context: ScenarioContext) throws {
            let pins = harness.features.pins
            let pinID = try pins.add(harness.desktop, source: nil, displayScale: 2)
            do {
                let pin = PinPanel(pinID: pinID, model: pins)
                context.check("a pin is a normal-level window", pin.level == .normal, "level \(pin.level.rawValue)")
                context.check("a pin does not float", !pin.isFloatingPanel)
                context.check("a pin has a title switchers can show", !pin.title.isEmpty)
                context.check(
                    "a pin is still shown on every Space",
                    pin.collectionBehavior.isSuperset(of: SpacePolicy.joinsAllSpaces),
                    "raw=\(pin.collectionBehavior.rawValue)")
                pin.close()
            }
            pins.close(pinID)
        }

        static func plainWindow() -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled, .closable],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }

        /// FR-01: opening Recortia shows a window (onboarding first, then Settings) so it is visible
        /// in ⌘Tab and the Dock; "Open at login" stays silent once onboarding is complete (FR-01
        /// requires the first launch to explain local processing). The login marker is what macOS puts
        /// on the open-application event of a login item.
        static func launchPresentation(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            func openEvent(loginItem: Bool) -> NSAppleEventDescriptor {
                let event = NSAppleEventDescriptor(
                    eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                    targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID))
                if loginItem {
                    event.setParam(
                        NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
                        forKeyword: AEKeyword(keyAEPropData))
                }
                return event
            }
            context.check(
                "an open event marked as a login item is a login launch",
                LaunchKind(openEvent: openEvent(loginItem: true)) == .loginItem)
            context.check(
                "a plain open event is a launch by the person",
                LaunchKind(openEvent: openEvent(loginItem: false)) == .user)
            context.check("a launch without an event counts as the person's", LaunchKind(openEvent: nil) == .user)
            context.check(
                "first launch shows onboarding",
                LaunchWindow.choose(onboardingPending: true, kind: .user, opensFiles: false) == .onboarding
                    && LaunchWindow.choose(onboardingPending: true, kind: .loginItem, opensFiles: false) == .onboarding)
            context.check(
                "opening Recortia shows Settings",
                LaunchWindow.choose(onboardingPending: false, kind: .user, opensFiles: false) == .settings)
            context.check(
                "Open at login shows no window",
                LaunchWindow.choose(onboardingPending: false, kind: .loginItem, opensFiles: false) == .none)
            context.check(
                "a launch to open files shows only their editors, even during onboarding",
                LaunchWindow.choose(onboardingPending: true, kind: .user, opensFiles: true) == .none
                    && LaunchWindow.choose(onboardingPending: false, kind: .user, opensFiles: true) == .none)
            try await hiddenMenuBarIcon(harness, context)
        }

        /// With the menu-bar icon hidden, opening Recortia again (a Dock click or relaunch reaches
        /// `handleReopen`) shows the real Settings window, and closing it keeps Recortia running.
        private static func hiddenMenuBarIcon(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let preferences = harness.settings.preferences
            defer {
                harness.settings.update {
                    $0.showsMenuBarIconChoice = preferences.showsMenuBarIconChoice
                    $0.hasExplainedHiddenMenuBarIcon = preferences.hasExplainedHiddenMenuBarIcon
                    $0.keepsRunningInMenuBarChoice = preferences.keepsRunningInMenuBarChoice
                }
            }
            harness.settings.update {
                $0.showsMenuBarIcon = false
                $0.keepsRunningInMenuBar = true
            }
            func settingsWindow() -> NSWindow? {
                NSApp.windows.first { $0.isVisible && $0.contentViewController is NSTabViewController }
            }
            try context.require("no Settings window is open before reopening", settingsWindow() == nil)
            let terminations = harness.terminations.count
            harness.app.handleReopen(hasVisibleWindows: false)
            let shown = await E2EWait.until(timeout: .seconds(5)) { settingsWindow() != nil }
            context.check("with the icon hidden, opening Recortia again shows Settings", shown)
            settingsWindow()?.close()
            context.check(
                "closing Settings with the icon hidden returns Recortia to the menu bar without quitting",
                await E2EWait.until(timeout: .seconds(3)) { NSApp.activationPolicy() == .accessory }
                    && harness.terminations.count == terminations, policy())
        }

        /// Orders `window` in the way presenting code does, parked offscreen and transparent.
        static func show(_ window: NSWindow, _ presence: AppPresence) {
            E2ESnapshot.park(window)
            window.alphaValue = 0
            presence.windowWillAppear()
            window.orderBack(nil)
        }

        /// The menu bar shows Recortia's own menu while it is regular: Settings and a Quit that goes
        /// through `applicationShouldTerminate` (unexported-edits confirmation).
        private static func checkAppMenu(_ context: ScenarioContext) {
            let items = allItems(NSApp.mainMenu)
            let settings = items.first { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command }
            context.check(
                "the app menu has Settings… (⌘,)", settings != nil, items.map(\.title).joined(separator: ", "))
            let quit = items.first { $0.keyEquivalent == "q" && $0.keyEquivalentModifierMask == .command }
            context.check(
                "the app menu's Quit (⌘Q) terminates through the app delegate",
                quit?.action == #selector(NSApplication.terminate(_:)), String(describing: quit?.action))
        }

        private static func allItems(_ menu: NSMenu?) -> [NSMenuItem] {
            (menu?.items ?? []).flatMap { [$0] + allItems($0.submenu) }
        }

        static func policy() -> String {
            switch NSApp.activationPolicy() {
            case .regular: "regular"
            case .accessory: "accessory"
            case .prohibited: "prohibited"
            @unknown default: "unknown"
            }
        }
    }
#endif
