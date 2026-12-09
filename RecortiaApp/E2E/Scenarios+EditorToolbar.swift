#if DEBUG
    import AppKit
    import Domain
    import Features

    /// The editor's tools and actions live in the window's own toolbar (FR-04, FR-06), visible
    /// at the minimum and the default width, pressable through accessibility, without taking
    /// keyboard ownership from the canvas.
    @MainActor
    enum EditorToolbarScenarios {
        static let toolIdentifiers =
            [
                EditorTool.select, .hand, .crop, .text, .arrow, .line, .rectangle, .ellipse, .freehand, .highlighter,
                .step, .redact,
            ].map { "tool.\($0.rawValue)" }
        static let actionIdentifiers = [
            "toolMenu.effects", "toolMenu.measure", "toolbar.undo", "toolbar.redo", "toolbar.copy", "toolbar.save",
            "toolbar.pin", "toolbar.dragOut",
        ]

        static func toolbar(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let controller = try await E2EActions.captureRegion(
                harness, CGRect(x: 180, y: 120, width: 700, height: 460), context)
            let model = controller.model
            let window = try context.unwrap("editor window", controller.window)
            window.orderFront(nil)
            let content = try context.unwrap("editor content view", window.contentView)
            let frameView = try context.unwrap("editor frame view", content.superview)
            await E2ESnapshot.settle(frameView)

            let toolbar = window.toolbar
            context.check("the editor window has a toolbar", toolbar != nil)
            context.check(
                "the content view no longer draws the tool strip",
                !containsLabel(EditorStrings.name(EditorTool.redact), in: content))
            for identifier in toolIdentifiers + actionIdentifiers {
                context.check(
                    "\(identifier) is in the window's toolbar",
                    E2EAccessibilityControl.isPresent(identifier, in: frameView)
                        && !E2EAccessibilityControl.isPresent(identifier, in: content))
            }

            for (width, shot) in [(980.0, "minimum-light"), (1100.0, "default-light")] {
                window.setContentSize(NSSize(width: width, height: 720))
                await E2ESnapshot.settle(frameView)
                checkAllVisible(toolbar, width: width, context)
                context.snapshot(frameView, shot: shot)
            }

            try E2EAccessibilityControl.pressCheckingEffect("tool.arrow", in: frameView, context)
            try context.require("toolbar Arrow selects the arrow tool", await E2EWait.until { model.tool == .arrow })
            await E2ESnapshot.settle(frameView)
            context.check(
                "toolbar Arrow reports the selected tool",
                try E2EAccessibilityControl.text(.value, for: "tool.arrow", in: frameView, context)
                    == String(localized: "Selected tool", table: "Editor"))

            let effectsItems = try await choose(.blur, from: "toolMenu.effects", in: frameView, context)
            context.check(
                "Effects lists blur, pixelate, erase, spotlight and magnifier",
                effectsItems.map(\.title)
                    == [EditorTool.blur, .pixelate, .erase, .spotlight, .magnifier].map { EditorStrings.name($0) },
                "\(effectsItems.map(\.title))")
            try context.require("Effects chooses Blur", await E2EWait.until { model.tool == .blur })
            await E2ESnapshot.settle(frameView)
            context.check(
                "Effects reports the selected tool",
                try E2EAccessibilityControl.text(.value, for: "toolMenu.effects", in: frameView, context)
                    == String(localized: "Selected tool", table: "Editor"))
            context.check(
                "Effects names the active Blur tool",
                try E2EAccessibilityControl.name(for: "toolMenu.effects", in: frameView, context)
                    .contains(EditorStrings.name(EditorTool.blur)))
            context.snapshot(frameView, shot: "effects-active")
            try E2EAccessibilityControl.pressCheckingEffect("tool.select", in: frameView, context)
            try context.require("toolbar Select selects", await E2EWait.until { model.tool == .select })
            await E2ESnapshot.settle(frameView)
            context.check(
                "a tool outside Effects clears its selected value",
                try E2EAccessibilityControl.text(.value, for: "toolMenu.effects", in: frameView, context).isEmpty)
            context.check(
                "Effects names its group again",
                try E2EAccessibilityControl.name(for: "toolMenu.effects", in: frameView, context)
                    == String(localized: "Effects", table: "Editor"))
            let measureItems = try await choose(.ruler, from: "toolMenu.measure", in: frameView, context)
            context.check(
                "Measure lists loupe, ruler and color picker, none checked",
                measureItems.map(\.title) == [EditorTool.loupe, .ruler, .colorPicker].map { EditorStrings.name($0) }
                    && measureItems.allSatisfy { !$0.checked }, "\(measureItems)")
            try context.require("Measure chooses Ruler", await E2EWait.until { model.tool == .ruler })
            await E2ESnapshot.settle(frameView)
            let reopened = try await choose(nil, from: "toolMenu.measure", in: frameView, context)
            context.check(
                "Measure checks the active Ruler",
                reopened.filter(\.checked).map(\.title) == [EditorStrings.name(.ruler)],
                "\(reopened)")

            // Each grouped tool keeps its own help, with its single-key shortcut, on the menu button
            // while it is active; otherwise the button shows the group's help. (SwiftUI sets no
            // NSMenuItem tooltip for the entries' own help on macOS 27.3, so the entries are not checked.)
            let groups: [(String, [EditorTool], String)] = [
                (
                    "toolMenu.effects", [.blur, .pixelate, .erase, .spotlight, .magnifier],
                    String(localized: "Effects: blur, pixelate, erase, spotlight and magnifier", table: "Editor")
                ),
                (
                    "toolMenu.measure", [.loupe, .ruler, .colorPicker],
                    String(localized: "Measure: loupe, ruler and color picker", table: "Editor")
                ),
            ]
            for (identifier, tools, groupHelp) in groups {
                model.selectTool(.select)
                await E2ESnapshot.settle(frameView)
                context.check(
                    "\(identifier) shows its group help with a tool outside it active",
                    (try? E2EAccessibilityControl.help(for: identifier, in: frameView, context)) == groupHelp,
                    "\(String(describing: try? E2EAccessibilityControl.help(for: identifier, in: frameView, context)))")
                for tool in tools {
                    model.selectTool(tool)
                    await E2ESnapshot.settle(frameView)
                    let shown = try? E2EAccessibilityControl.help(for: identifier, in: frameView, context)
                    context.check(
                        "\(identifier) shows \(tool.rawValue)'s help while it is active",
                        shown == EditorStrings.help(tool), "\(String(describing: shown))")
                }
            }

            context.check(
                "Undo is disabled with nothing to undo",
                try !E2EAccessibilityControl.isEnabled("toolbar.undo", in: frameView, context))
            E2EActions.drag(model, .rectangle, from: E2EActions.point(40, 40), to: E2EActions.point(240, 160))
            await E2ESnapshot.settle(frameView)
            context.check(
                "Undo follows canUndo",
                try E2EAccessibilityControl.isEnabled("toolbar.undo", in: frameView, context) == model.canUndo
                    && model.canUndo)
            context.check(
                "Redo follows canRedo",
                try E2EAccessibilityControl.isEnabled("toolbar.redo", in: frameView, context) == model.canRedo
                    && !model.canRedo)
            try E2EAccessibilityControl.pressCheckingEffect("toolbar.undo", in: frameView, context)
            try context.require("toolbar Undo undoes", await E2EWait.until { model.canRedo })
            await E2ESnapshot.settle(frameView)
            context.check(
                "Redo becomes enabled after Undo",
                try E2EAccessibilityControl.isEnabled("toolbar.redo", in: frameView, context))
            try E2EAccessibilityControl.pressCheckingEffect("toolbar.redo", in: frameView, context)
            try context.require("toolbar Redo redoes", await E2EWait.until { model.canUndo && !model.canRedo })

            let clipboardChanges = harness.clipboard.pasteboard.changeCount
            let snapshots = harness.exportGate.snapshotCount
            try E2EAccessibilityControl.pressCheckingEffect("toolbar.copy", in: frameView, context)
            try context.require(
                "toolbar Copy writes the image clipboard through the export path",
                await E2EWait.until {
                    harness.clipboard.pasteboard.changeCount != clipboardChanges
                        && harness.exportGate.snapshotCount > snapshots
                })

            // Keyboard ownership qualifies only in a visible, key, active, frontmost window: the owned
            // host takes the foreground and yields it, and missing readiness fails the scenario.
            let canvas = try context.unwrap("editor canvas", controller.canvasView)
            let foreground = try await E2EForegroundFixture.start(context)
            defer { foreground.requestStop() }
            window.center(on: ScreenChoice.screen())
            try await foreground.activate(window, context)
            await E2ESnapshot.settle(frameView, for: .milliseconds(300))
            try context.require("the canvas owns the keyboard", window.makeFirstResponder(canvas))
            try E2EAccessibilityControl.pressCheckingEffect("tool.rectangle", in: frameView, context)
            try context.require("toolbar Rectangle selects", await E2EWait.until { model.tool == .rectangle })
            context.check("a toolbar tool leaves the canvas first responder", window.firstResponder === canvas)
            try E2EAccessibilityControl.click("tool.line", in: frameView, context)
            await E2ESnapshot.settle(frameView)
            try context.require("clicking toolbar Line selects it", await E2EWait.until { model.tool == .line })
            context.check("a clicked toolbar tool leaves the canvas first responder", window.firstResponder === canvas)
            try E2EActions.postKey(characters: "o", keyCode: 31, in: window)
            await E2ESnapshot.settle(frameView)
            context.check(
                "after a toolbar click the canvas still receives keys (O selects Ellipse)",
                await E2EWait.until { model.tool == .ellipse } && window.firstResponder === canvas,
                "tool \(model.tool.rawValue), responder \(String(describing: window.firstResponder.map { type(of: $0) }))"
            )

            // View › Hide/Show Sidebar (⌃⌘S) and Hide/Show Inspector (⌃⌘I) collapse the opaque
            // columns of the key editor. Each toggle is driven once through its menu item and once
            // through its shortcut, at the minimum width, and the toolbar keeps every item.
            window.setContentSize(NSSize(width: 980, height: 720))
            await E2ESnapshot.settle(frameView)
            let toggles: [(EditorPane, String, String, String, UInt16)] = [
                (
                    .sidebar, String(localized: "Hide Sidebar", table: "Editor"),
                    String(localized: "Show Sidebar", table: "Editor"), "s", 1
                ),
                (
                    .inspector, String(localized: "Hide Inspector", table: "Editor"),
                    String(localized: "Show Inspector", table: "Editor"), "i", 34
                ),
            ]
            for (pane, hide, show, key, keyCode) in toggles {
                let item = try context.unwrap("the \(hide) split item", controller.splitItem(pane))
                context.check("\(hide): the column starts expanded", !item.isCollapsed)
                let command = try context.unwrap(
                    "the View menu has \(hide)", viewCommand(hide),
                    menuItems(NSApp.mainMenu).map(\.title).joined(separator: ", "))
                context.check(
                    "\(hide) uses ⌃⌘\(key.uppercased())",
                    command.keyEquivalent == key && command.keyEquivalentModifierMask == [.control, .command])
                context.check(
                    "\(hide) is enabled for the key editor", command.isEnabled, menuState(command, window))
                let menu = try context.unwrap("\(hide) has a menu", command.menu)
                menu.performActionForItem(at: menu.index(of: command))
                await E2ESnapshot.settle(frameView, for: .milliseconds(600))
                context.check("the \(hide) menu item collapses the column", item.isCollapsed)
                checkAllVisible(toolbar, width: window.contentLayoutRect.width, context)
                context.check("the View menu then offers \(show)", viewCommand(show) != nil)
                try E2EActions.postKey(
                    characters: key, keyCode: keyCode, modifiers: [.control, .command], in: window)
                await E2ESnapshot.settle(frameView, for: .milliseconds(600))
                context.check("⌃⌘\(key.uppercased()) restores the column", !item.isCollapsed)
            }
            context.check("the canvas keeps the keyboard after the toggles", window.firstResponder === canvas)

            // View › Focus Mode (⌥⌘F) collapses both columns and then restores exactly the prior
            // state, here a sidebar the person had already hidden. In between, Zoom to Fit centres
            // the document above the floating status strip rather than under it.
            let sidebarItem = try context.unwrap("the sidebar split item", controller.splitItem(.sidebar))
            let inspectorItem = try context.unwrap("the inspector split item", controller.splitItem(.inspector))
            let focus = try context.unwrap(
                "the View menu has Focus Mode", viewCommand(String(localized: "Focus Mode", table: "Editor")))
            context.check(
                "Focus Mode uses ⌥⌘F",
                focus.keyEquivalent == "f" && focus.keyEquivalentModifierMask == [.option, .command])
            controller.toggle(.sidebar)
            await E2ESnapshot.settle(frameView, for: .milliseconds(600))
            context.check("the sidebar is hidden before Focus Mode", sidebarItem.isCollapsed)
            try E2EActions.postKey(characters: "f", keyCode: 3, modifiers: [.option, .command], in: window)
            await E2ESnapshot.settle(frameView, for: .milliseconds(600))
            context.check(
                "⌥⌘F collapses both columns", sidebarItem.isCollapsed && inspectorItem.isCollapsed,
                "sidebar \(sidebarItem.isCollapsed), inspector \(inspectorItem.isCollapsed)")
            context.check(
                "the View menu then offers Exit Focus Mode",
                viewCommand(String(localized: "Exit Focus Mode", table: "Editor")) != nil)
            checkAllVisible(toolbar, width: window.contentLayoutRect.width, context)
            model.zoomToFit()
            await E2ESnapshot.settle(frameView)
            let fitted = model.viewport.viewRect(model.document.canvasRect)
            let strip = Double(EditorStatusBar.reservedHeight)
            let expectedTop = (model.viewportSize.height - strip - fitted.height) / 2
            context.check(
                "Zoom to Fit centres the document above the floating status strip",
                abs(fitted.minY - expectedTop) < 1 && fitted.maxY <= model.viewportSize.height - strip + 0.5,
                "document \(fitted.minY)...\(fitted.maxY), expected top \(expectedTop), viewport \(model.viewportSize.height)"
            )
            try E2EActions.postKey(characters: "f", keyCode: 3, modifiers: [.option, .command], in: window)
            await E2ESnapshot.settle(frameView, for: .milliseconds(600))
            context.check(
                "⌥⌘F again restores the prior columns (sidebar hidden, inspector shown)",
                sidebarItem.isCollapsed && !inspectorItem.isCollapsed,
                "sidebar \(sidebarItem.isCollapsed), inspector \(inspectorItem.isCollapsed)")
            controller.toggle(.sidebar)
            await E2ESnapshot.settle(frameView, for: .milliseconds(600))
            context.check("the sidebar returns after Focus Mode", !sidebarItem.isCollapsed)
            window.makeFirstResponder(canvas)

            // The commands act on a key editor only: with another window key they are disabled.
            let other = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered,
                defer: false)
            other.isReleasedWhenClosed = false
            other.collectionBehavior = SpacePolicy.followsActiveSpace
            other.makeKeyAndOrderFront(nil)
            await E2ESnapshot.settle(frameView, for: .milliseconds(300))
            for (_, hide, _, _, _) in toggles {
                context.check(
                    "\(hide) is disabled while another window is key", viewCommand(hide)?.isEnabled == false,
                    "key window is other: \(other.isKeyWindow)")
            }
            other.close()
            try await E2EAccessibilityControl.showAndActivate(window, context)
            await E2ESnapshot.settle(frameView, for: .milliseconds(300))
            context.check(
                "the commands return when the editor is key again",
                toggles.allSatisfy { viewCommand($0.1)?.isEnabled == true })
            window.makeFirstResponder(canvas)

            // Arrange holds the object commands the inspector no longer shows, for the key editor.
            let arrange = try context.unwrap(
                "the main menu has Arrange",
                NSApp.mainMenu?.items.first { $0.title == String(localized: "Arrange", table: "Editor") }?.submenu)
            let shape = try context.unwrap("a drawn rectangle", model.document.annotations.last)
            model.select(.annotation(shape.id))
            await E2ESnapshot.settle(frameView, for: .milliseconds(300))
            prepare(arrange)
            let expected =
                [
                    EditorArrangeCommand.order(.forward), .order(.backward), .order(.front), .order(.back),
                ].map(\.title) + [EditorArrangeCommand.alignTitle, EditorArrangeCommand.duplicate.title]
            let shown = arrange.items.filter { !$0.isSeparatorItem }
            context.check(
                "Arrange lists the z-order commands, Align and Duplicate", shown.map(\.title) == expected,
                "\(shown.map(\.title))")
            context.check(
                "Align lists its six alignments",
                shown.first { $0.title == EditorArrangeCommand.alignTitle }?.submenu?.items.map(\.title)
                    == EditorAlignment.allCases.map { EditorArrangeCommand.align($0).title })
            let duplicate = try context.unwrap(
                "Arrange has Duplicate", shown.first { $0.title == EditorArrangeCommand.duplicate.title })
            context.check(
                "Duplicate keeps ⌘D",
                duplicate.keyEquivalent == "d" && duplicate.keyEquivalentModifierMask == [.command])
            context.check("Duplicate is enabled with a selection in the key editor", duplicate.isEnabled)
            let count = model.document.annotations.count
            arrange.performActionForItem(at: arrange.index(of: duplicate))
            try context.require(
                "Arrange › Duplicate duplicates the selection",
                await E2EWait.until { model.document.annotations.count == count + 1 })
            model.undo()
            E2ESnapshot.park(window)

            // The remembered editor size is the content size, without the toolbar above it.
            let remembered = harness.settings.preferences.editorContentSize
            defer { harness.settings.update { $0.editorContentSize = remembered } }
            let chosen = NSSize(width: 1040, height: 640)
            window.setContentSize(chosen)
            await E2ESnapshot.settle(frameView)
            NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
            let stored = harness.settings.preferences.editorContentSize
            context.check(
                "the remembered size is the content size, not content plus toolbar",
                stored == Size(width: chosen.width, height: chosen.height)
                    && content.frame.size == chosen && window.frame.height - content.frame.height > 40,
                "stored \(String(describing: stored)), content \(content.frame.size), frame \(window.frame.size)")

            window.setContentSize(NSSize(width: 980, height: 560))
            window.appearance = NSAppearance(named: .darkAqua)
            await E2ESnapshot.settle(frameView)
            checkAllVisible(toolbar, width: 980, context)
            context.snapshot(frameView, shot: "compact-dark")
        }

        /// Every item the toolbar holds is in its visible set, so nothing sits in the overflow menu.
        private static func checkAllVisible(_ toolbar: NSToolbar?, width: Double, _ context: ScenarioContext) {
            let spacers: Set<NSToolbarItem.Identifier> = [.space, .flexibleSpace]
            let items = (toolbar?.items ?? []).filter { !spacers.contains($0.itemIdentifier) }
            let visible = Set((toolbar?.visibleItems ?? []).map(\.itemIdentifier))
            let hidden = items.filter { !visible.contains($0.itemIdentifier) }
            context.check(
                "at \(Int(width)) pt every toolbar item is visible", !items.isEmpty && hidden.isEmpty,
                "items \(items.count), visible \(visible.count), overflow \(hidden.map(\.itemIdentifier.rawValue))")
        }

        static func menuItems(_ menu: NSMenu?) -> [NSMenuItem] {
            (menu?.items ?? []).flatMap { [$0] + menuItems($0.submenu) }
        }

        /// What decides a main-menu command's state, for a failing check's detail.
        private static func menuState(_ item: NSMenuItem, _ window: NSWindow) -> String {
            "active \(NSApp.isActive), editor key \(window.isKeyWindow), keyWindow \(String(describing: NSApp.keyWindow.map { type(of: $0) })), "
                + "tracked editor \(EditorCommands.shared.keyEditor != nil), target \(String(describing: item.target.map { type(of: $0) })), "
                + "action \(String(describing: item.action)), menu delegate \(String(describing: item.menu?.delegate.map { type(of: $0) }))"
        }

        /// Brings a menu up to date as opening it does: its delegate refreshes the items, then the
        /// menu validates them.
        static func prepare(_ menu: NSMenu) {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
        }

        /// The main menu's item titled `title`, after the menus validate their items.
        static func viewCommand(_ title: String) -> NSMenuItem? {
            for menu in Set(menuItems(NSApp.mainMenu).compactMap(\.menu)) { prepare(menu) }
            // The refresh may replace items, so search the updated menus.
            return menuItems(NSApp.mainMenu).first { $0.title == title }
        }

        private static func choose(
            _ tool: EditorTool?, from identifier: String, in root: NSView, _ context: ScenarioContext
        ) async throws -> [E2EMenuEntry] {
            try await E2EAccessibilityControl.chooseFromMenu(
                tool.map(EditorStrings.name), opening: identifier, in: root, context)
        }

        /// Whether any view or accessibility element under `root` carries `label`.
        private static func containsLabel(_ label: String, in root: NSView) -> Bool {
            var visited: Set<ObjectIdentifier> = []
            var remaining = 4096
            func walk(_ element: Any, depth: Int) -> Bool {
                guard depth < 64, remaining > 0, let object = element as? NSObject,
                    visited.insert(ObjectIdentifier(object)).inserted
                else { return false }
                remaining -= 1
                if object.responds(to: NSSelectorFromString("accessibilityLabel")),
                    object.value(forKey: "accessibilityLabel") as? String == label
                {
                    return true
                }
                if object.responds(to: NSSelectorFromString("accessibilityChildren")),
                    let children = object.value(forKey: "accessibilityChildren") as? [Any],
                    children.contains(where: { walk($0, depth: depth + 1) })
                {
                    return true
                }
                if let view = element as? NSView {
                    return view.subviews.contains { walk($0, depth: depth + 1) }
                }
                return false
            }
            return walk(root, depth: 0)
        }
    }
#endif
