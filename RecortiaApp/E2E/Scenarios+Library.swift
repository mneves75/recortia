#if DEBUG
    import AppKit
    import Domain
    import Features
    import MacPlatform
    import RecortiaFixtures

    /// Library window HIG, toolbar visibility, Light/Dark chrome contrast, search filter,
    /// Grid/List mode switching, and Trash + Undo Trash verification (ADR-015, HIG).
    @MainActor
    enum LibraryScenarios {
        static func library(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let root = harness.output.workDirectory.appending(path: "library-e2e", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let store = LibraryStore()
            let sampleImageA = try E2EDrawing.image(size: CGSize(width: 240, height: 150), scale: 1) { rect in
                NSColor.systemBlue.setFill()
                rect.fill()
            }
            let sampleImageB = try E2EDrawing.image(size: CGSize(width: 240, height: 150), scale: 1) { rect in
                NSColor.systemGreen.setFill()
                rect.fill()
            }
            let editorA = try await harness.openImported(sampleImageA, name: "library-sample-a.png")
            defer { editorA.window?.close() }
            let editorB = try await harness.openImported(sampleImageB, name: "library-sample-b.png")
            defer { editorB.window?.close() }
            let snapA = try await harness.features.export.makeSanitizedSnapshot(
                for: editorA.model.session, options: ExportOptions())
            let snapB = try await harness.features.export.makeSanitizedSnapshot(
                for: editorB.model.session, options: ExportOptions())
            let savedA = try store.save(
                snapA, in: root, appName: "Safari Research Workspace North", organizeByApp: true)
            let savedB = try store.save(snapB, in: root, appName: nil, organizeByApp: false)

            let model = LibraryModel()
            let controller = LibraryWindowController(
                model: model,
                onChooseFolder: {},
                onOpenInEditor: { _ in },
                onRevealInFinder: { _ in })
            let window = try context.unwrap("library window", controller.window)
            defer { window.close() }

            model.reload(root: root)
            E2ESnapshot.park(window, appearance: .aqua)
            window.setContentSize(NSSize(width: 820, height: 540))
            window.orderFront(nil)
            let content = try context.unwrap("library content view", window.contentView)
            let frameView = try context.unwrap("library frame view", content.superview)
            await E2ESnapshot.settle(frameView, for: .milliseconds(300))

            try context.require("library scanned two items", await E2EWait.until { model.items.count == 2 })

            // Verify unified toolbar at minimum width has no overflow items (ignoring SwiftUI's internal split separator).
            let spacers: Set<NSToolbarItem.Identifier> = [
                .space, .flexibleSpace, .sidebarTrackingSeparator,
                NSToolbarItem.Identifier("com.apple.SwiftUI.splitViewSeparator-0"),
            ]
            let items = (window.toolbar?.items ?? []).filter { !spacers.contains($0.itemIdentifier) }
            let visible = Set((window.toolbar?.visibleItems ?? []).map(\.itemIdentifier))
            let hidden = items.filter { !visible.contains($0.itemIdentifier) }
            context.check(
                "library toolbar has no overflow items at 820 pt",
                !items.isEmpty && hidden.isEmpty,
                "items=\(items.count), visible=\(visible.count), overflow=\(hidden.map(\.itemIdentifier.rawValue))")

            try context.require(
                "library toolbar AX nodes are materialized",
                await E2EWait.until {
                    (try? E2EAccessibilityControl.isEnabled("library.refresh", in: frameView, context)) == true
                })
            for id in [
                "library.viewMode.grid", "library.viewMode.list", "library.stitch", "library.exportPDF",
                "library.cleanup", "library.undoTrash", "library.refresh",
            ] {
                context.check(
                    "\(id) is present in library frame",
                    E2EAccessibilityControl.isPresent(id, in: frameView))
            }

            func toolbarFrames() throws -> [NSRect] {
                try ["library.refresh", "library.stitch", "library.undoTrash", "library.exportPDF"].map {
                    try E2EAccessibilityControl.frame($0, in: frameView, context)
                }
            }
            let initialFrames = try toolbarFrames()
            context.snapshot(frameView, shot: "grid-light")
            await context.darkCompanion(frameView, in: window, shot: "grid", surface: "library")

            model.searchQuery = "Safari"
            await E2ESnapshot.settle(frameView)
            context.check(
                "search query filters displayed items",
                model.filteredItems.count == 1 && model.filteredItems.first?.relativePath == savedA.relativePath,
                "filtered=\(model.filteredItems.count), total=\(model.items.count), b=\(savedB.relativePath)")
            context.check("Toolbar frames stable after search", try toolbarFrames() == initialFrames)
            model.searchQuery = ""

            try E2EAccessibilityControl.pressCheckingEffect("library.viewMode.list", in: frameView, context)
            try context.require("switched to list view mode", await E2EWait.until { model.viewMode == .list })
            await E2ESnapshot.settle(frameView)
            context.check("Toolbar frames stable after list", try toolbarFrames() == initialFrames)
            context.snapshot(frameView, shot: "list-light")
            try E2EAccessibilityControl.pressCheckingEffect("library.viewMode.grid", in: frameView, context)
            try context.require("switched back to grid view mode", await E2EWait.until { model.viewMode == .grid })

            context.check(
                "Undo Trash starts disabled",
                try !E2EAccessibilityControl.isEnabled("library.undoTrash", in: frameView, context))
            model.trashItems(model.items.filter { $0.relativePath == savedA.relativePath }, in: root)
            try context.require(
                "trashing item leaves one item and enables Undo Trash",
                await E2EWait.until { model.items.count == 1 && model.canUndoTrash })
            await E2ESnapshot.settle(frameView)
            context.check(
                "Undo Trash toolbar button becomes enabled after Trash",
                try E2EAccessibilityControl.isEnabled("library.undoTrash", in: frameView, context))

            context.check("Toolbar frames stable after trash", try toolbarFrames() == initialFrames)
            try E2EAccessibilityControl.pressCheckingEffect("library.undoTrash", in: frameView, context)
            try context.require(
                "Undo Trash restores the trashed capture",
                await E2EWait.until { model.items.count == 2 && !model.canUndoTrash })

            let selected = try context.unwrap("row to keep selected", model.items.first)
            model.toggleSelection(selected.id, extending: false)
            _ = try store.save(snapB, in: root, appName: "Safari Research Workspace South", organizeByApp: true)
            try E2EAccessibilityControl.pressCheckingEffect("library.refresh", in: frameView, context)
            try context.require(
                "Refresh discovers the new capture and keeps the original selection",
                await E2EWait.until { model.items.count == 3 && model.selectedItems == [selected] })
            await E2ESnapshot.settle(frameView)
            context.check("Toolbar frames stable after refresh", try toolbarFrames() == initialFrames)
            context.snapshot(frameView, shot: "long-folders")
            try await checkThumbnailCapture(harness, context, root: root)
        }

        /// The Library keeps every capture, also one whose follow-up is the thumbnail (ADR-015).
        private static func checkThumbnailCapture(
            _ harness: E2EHarness, _ context: ScenarioContext, root: URL
        ) async throws {
            let store = LibraryStore()
            let before = try store.scan(root: root).count
            let bookmark = try root.bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            harness.settings.update {
                $0.libraryFolderBookmark = bookmark
                $0.keepsLocalLibrary = true
                $0.libraryOrganizesByApp = false
                $0.afterCapture = .showQuickActions
                $0.exportFormat = .jpeg
            }
            let known = Set(try store.scan(root: root).map(\.filename))
            defer {
                harness.settings.update {
                    $0.exportFormat = .png
                    $0.keepsLocalLibrary = false
                    $0.libraryFolderBookmark = nil
                    $0.afterCapture = .openEditor
                }
                harness.features.quickActions.dismiss()
                harness.permission.isGranted = true
                harness.exportGate.holdNextSnapshot = false
                harness.exportGate.release()
            }
            let capture = harness.features.capture
            harness.app.perform(.captureRegion)
            try context.require(
                "the region is captured",
                capture.commitRegionNow(
                    E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
            context.check(
                "a capture shown as a thumbnail is saved to the Library",
                await E2EWait.until { (try? store.scan(root: root).count) == before + 1 },
                "\((try? store.scan(root: root).count) ?? -1) of \(before + 1)")
            let added = try store.scan(root: root).map(\.filename).filter { !known.contains($0) }
            context.check(
                "the Library keeps a PNG while exports are JPEG",
                try added.count == 1
                    && added.allSatisfy {
                        try Data(contentsOf: root.appending(path: $0)).starts(with: [0x89, 0x50, 0x4E, 0x47])
                            && $0.hasSuffix(".png")
                    }, "\(added)")

            // The person closes the thumbnail while its Library copy is still being rendered.
            harness.features.quickActions.dismiss()
            let gate = harness.exportGate
            gate.holdNextSnapshot = true
            harness.app.perform(.captureRegion)
            try context.require(
                "a second region is captured",
                capture.commitRegionNow(
                    E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
            try context.require("its Library copy waits at the render", await E2EWait.until { gate.isWaiting })
            harness.features.quickActions.dismiss()
            gate.release()
            context.check(
                "a capture is saved to the Library although its thumbnail closed first",
                await E2EWait.until { (try? store.scan(root: root).count) == before + 2 },
                "\((try? store.scan(root: root).count) ?? -1) of \(before + 2)")
            let kept = before + 2

            // Automatic Pin: access is withdrawn while the Library copy is still being rendered. The
            // automatic copy waits too, so the pin after it is still on its way.
            harness.settings.update { ($0.afterCapture, $0.autoCopy) = (.pin, true) }
            for closesPins in [false, true] {
                let when = closesPins ? "and its pin closed" : "alone"
                let pinMessagesBefore = harness.messages.values.count
                gate.holdsAllSnapshots = true
                harness.app.perform(.captureRegion)
                try context.require(
                    "the region for the pin is captured (\(when))",
                    capture.commitRegionNow(
                        E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
                try context.require(
                    "the Library copy waits at the render, before the pin (\(when))",
                    await E2EWait.until { gate.waitingCount == 2 }
                        && harness.features.quickActions.isPreparingAutomaticPin)
                harness.permission.isGranted = false
                if closesPins { harness.features.quickActions.cancelAutomaticPin() }
                gate.release()
                try context.require(
                    "the withdrawn capture's exports end (\(when))",
                    await E2EWait.until { harness.app.automaticExportsInFlight == 0 })
                let after = try store.scan(root: root).count
                context.check(
                    "a capture whose screen access was withdrawn is not saved to the Library (\(when))", after == kept,
                    "\(after) of \(kept)")
                if !closesPins {
                    let pinMessages = Array(harness.messages.values.dropFirst(pinMessagesBefore))
                    context.check(
                        "a withdrawn automatic pin reports screen permission denial once",
                        pinMessages == [.capture(.permissionDenied)], "\(pinMessages)")
                }
                gate.holdsAllSnapshots = false
                harness.permission.isGranted = true
            }

            // Automatic Pin: if access flips only after pinning completes, the Library copy must
            // still surface the permission denial instead of silently disappearing.
            harness.settings.update { ($0.afterCapture, $0.autoCopy) = (.pin, false) }
            let latePinMessagesBefore = harness.messages.values.count
            let pinsBefore = Set(harness.features.pins.pins.map(\.id))
            gate.holdNextSnapshot = true
            harness.app.perform(.captureRegion)
            try context.require(
                "the late-withdrawal region for the pin is captured",
                capture.commitRegionNow(
                    E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
            try context.require(
                "the late-withdrawal pin appears",
                await E2EWait.until { harness.features.pins.pins.count > pinsBefore.count })
            try context.require(
                "the late-withdrawal Library copy waits at the render", await E2EWait.until { gate.isWaiting })
            harness.permission.isGranted = false
            gate.release()
            try context.require(
                "the late-withdrawal exports end", await E2EWait.until { harness.app.automaticExportsInFlight == 0 })
            let latePinMessages = Array(harness.messages.values.dropFirst(latePinMessagesBefore))
            let lateAfter = try store.scan(root: root).count
            context.check(
                "a Library copy dropped by late permission loss after Pin reports denial once",
                latePinMessages == [.capture(.permissionDenied)] && lateAfter == kept,
                "\(latePinMessages)")
            for pin in harness.features.pins.pins where !pinsBefore.contains(pin.id) {
                harness.features.pins.close(pin.id)
            }
            harness.permission.isGranted = true

            // Both withdrawals happen while the Library copy is still being rendered.
            harness.settings.update { ($0.afterCapture, $0.autoCopy) = (.showQuickActions, false) }
            func checkWithdrawn(_ reason: String, by withdraw: () async throws -> Void) async throws {
                gate.holdNextSnapshot = true
                harness.app.perform(.captureRegion)
                try context.require(
                    "a region is captured (\(reason))",
                    capture.commitRegionNow(
                        E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
                try context.require(
                    "the Library copy waits at the render (\(reason))", await E2EWait.until { gate.isWaiting })
                try await withdraw()
                gate.release()
                try context.require(
                    "the exports end (\(reason))",
                    await E2EWait.until { harness.app.automaticExportsInFlight == 0 })
                let count = try store.scan(root: root).count
                context.check(
                    "no older copy is saved to the Library (\(reason))", count == kept, "\(count) of \(kept)")
            }
            try await checkWithdrawn("redacted in an editor opened from the thumbnail") {
                try context.require(
                    "the thumbnail shows", await E2EWait.until { harness.features.quickActions.isShown })
                let editors = harness.editors.controllers.count
                harness.features.quickActions.openInEditor()
                let editor = try await E2EActions.waitForNewEditor(harness, after: editors, context)
                E2EActions.drag(
                    editor.model, .redact, from: E2EActions.point(20, 20), to: E2EActions.point(80, 60))
                context.check("the redaction lands", editor.model.document.masks.count == 1)
            }
            try await checkWithdrawn("Library turned off and on again") {
                harness.settings.update { $0.keepsLocalLibrary = false }
                harness.settings.update { $0.keepsLocalLibrary = true }
            }
            try await checkFailedCopy(harness, context, root: root)
            try await checkMaskedCapture(harness, context, root: root)
        }

        /// Nothing else keeps a capture whose thumbnail closes, so a copy that fails says so.
        private static func checkFailedCopy(
            _ harness: E2EHarness, _ context: ScenarioContext, root: URL
        ) async throws {
            let files = FileManager.default
            try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
            let before = harness.messages.values.count
            harness.app.perform(.captureRegion)
            try context.require(
                "a region is captured for a folder that cannot be written",
                harness.features.capture.commitRegionNow(
                    E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
            _ = await E2EWait.until { harness.messages.values.count > before }
            try context.require(
                "its exports end", await E2EWait.until { harness.app.automaticExportsInFlight == 0 })
            let messages = harness.messages.values.dropFirst(before).map(\.title)
            context.check(
                "a failed Library copy is reported once",
                messages == [String(localized: "This capture was not added to the library")], "\(messages)")
        }

        /// With automatic masking on, the Library keeps the masked capture and nothing earlier
        /// (ADR-015): nothing while the masks are pending, and nothing when masking fails.
        private static func checkMaskedCapture(
            _ harness: E2EHarness, _ context: ScenarioContext, root: URL
        ) async throws {
            func saved() throws -> Set<String> { Set(try LibraryStore().scan(root: root).map(\.relativePath)) }
            func secretPixels(_ path: String) throws -> Int {
                AutoRedactionScenarios.secretBackground(
                    in: try E2EActions.decode(try Data(contentsOf: root.appending(path: path)), path, context))
            }
            let known = try saved()
            let unmasked = try known.map(secretPixels).max() ?? 0
            context.check("control: a capture saved without masking shows the secret", unmasked > 0, "\(unmasked)")
            let detection = harness.sensitiveText
            harness.settings.update { $0.autoRedactsSensitiveText = true }
            detection.regions = [AutoRedactionScenarios.secretPixels]
            for fails in [true, false] {
                detection.holds = true
                detection.fails = fails
                harness.app.perform(.captureRegion)
                try context.require(
                    "a region is captured with masking on",
                    harness.features.capture.commitRegionNow(
                        E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
                try context.require("masking is pending", await E2EWait.until { detection.isWaiting })
                context.check("nothing is saved to the Library while masking is pending", try saved() == known)
                detection.release()
                try context.require(
                    "the exports end after masking", await E2EWait.until { harness.app.automaticExportsInFlight == 0 })
                if fails {
                    context.check("a capture whose masking failed is not saved to the Library", try saved() == known)
                } else {
                    let secrets = try saved().subtracting(known).map(secretPixels)
                    context.check("the masked capture is saved to the Library, masked", secrets == [0], "\(secrets)")
                }
            }
        }
    }
#endif
