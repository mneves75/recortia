#if DEBUG
    import AppKit
    import Domain
    import Features
    import ImageIO
    import MacPlatform

    /// ADR-015 through the real app and the real Library window. Every file lives in this run's
    /// work directory, and Trash is a folder there too: the person's Trash, Pictures folder and
    /// pasteboard are never touched (Copy goes to the run's private pasteboard).
    @MainActor
    enum LibraryScenarios {
        static func library(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let work = harness.output.workDirectory.resolvingSymlinksInPath()
            let root = work.appendingPathComponent("library", isDirectory: true)
            let trashBin = work.appendingPathComponent("library-trash", isDirectory: true)
            let outside = work.appendingPathComponent("library-outside", isDirectory: true)
            for dir in [root, trashBin, outside] {
                try? FileManager.default.removeItem(at: dir)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            defer {
                harness.settings.update {
                    $0.keepsLocalLibrary = false
                    $0.libraryFolderBookmark = nil
                }
            }
            func pngs(in dir: URL) -> [String] {
                ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                    .filter { $0.hasSuffix(".png") }.sorted()
            }

            // 1. A capture with the library on keeps one sanitized PNG; with it off, nothing.
            _ = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            try? await Task.sleep(for: .milliseconds(300))
            context.check("with the library off a capture keeps nothing", pngs(in: root).isEmpty)
            harness.editors.closeAll()
            let bookmark = try root.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            harness.settings.update {
                $0.libraryFolderBookmark = bookmark
                $0.keepsLocalLibrary = true
                $0.libraryOrganizesByApp = false
            }
            let editor = try await E2EActions.captureRegion(harness, SyntheticDesktop.notesWindow, context)
            context.check(
                "with the library on the capture is kept as one PNG",
                await E2EWait.until { pngs(in: root).count == 1 }, pngs(in: root).joined(separator: ","))
            if let name = pngs(in: root).first {
                let data = try Data(contentsOf: root.appendingPathComponent(name))
                let source = CGImageSourceCreateWithData(data as CFData, nil)
                let image = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                context.check(
                    "the kept file is a decodable PNG", image.map { $0.width > 0 && $0.height > 0 } == true)
                context.check(
                    "the editor stays open and unchanged by the save", !editor.model.isClosed)
            }
            harness.editors.closeAll()
            harness.settings.update {
                $0.keepsLocalLibrary = false
                $0.libraryFolderBookmark = nil
            }

            // 2. The Library window over planted captures, an index and a hostile symlink.
            let keptCount = pngs(in: root).count
            let png = try fixturePNG()
            for name in ["Notes-1.png", "Notes-2.png", "Loose.png"] {
                try png.write(to: root.appendingPathComponent(name))
            }
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("Safari"), withIntermediateDirectories: false)
            try png.write(to: root.appendingPathComponent("Safari/Page.png"))
            try png.write(to: outside.appendingPathComponent("secret.png"))
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("link.png"),
                withDestinationURL: outside.appendingPathComponent("secret.png"))
            let index = #"{"version":1,"sourceApps":{"Notes-1.png":"Notes","Notes-2.png":"Notes","link.png":"Evil"}}"#
            try Data(index.utf8).write(to: root.appendingPathComponent(LibraryIndex.fileName))

            let model = LibraryModel(
                store: LibraryStore(trasher: { url in
                    let bin = trashBin.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
                    let target = bin.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: target)
                    return target
                }))
            let copiesBefore = harness.clipboard.writeCount
            var copyOutcome: ExportOutcome?
            let controller = LibraryWindowController(
                model: model, onChooseFolder: {}, onOpenInEditor: { _ in }, onRevealInFinder: { _ in },
                onCopy: { item in
                    Task {
                        copyOutcome = await model.copy(
                            item, importer: harness.features.importer.imageImporter,
                            assets: harness.features.services.assets, export: harness.features.export)
                    }
                })
            let window = try context.unwrap("the library window", controller.window)
            window.appearance = NSAppearance(named: .aqua)
            defer { window.close() }
            await model.refresh(root: root)
            model.viewMode = .list
            // The window's own default size, where every bar must fit without truncation.
            window.setContentSize(NSSize(width: 820, height: 540))
            E2ESnapshot.park(window)
            // Ordered in (still offscreen, never activated) so SwiftUI can attach the Organize sheet.
            window.orderFrontRegardless()
            let content = try context.unwrap("library content", window.contentView)
            await E2ESnapshot.settle(content, for: .milliseconds(400))

            let paths = model.items.map(\.relativePath).sorted()
            context.check(
                "the library lists the kept capture, the planted ones and the folder, never the symlink",
                paths.count == 4 + keptCount && !paths.contains("link.png")
                    && paths.contains("Safari/Page.png"), paths.joined(separator: ","))
            context.check(
                "the window title is localized",
                window.title == String(localized: "Recortia Library"), window.title)
            context.snapshot(content, shot: "library-list")
            await context.darkCompanion(content, in: window, shot: "library-list", surface: "library list")

            // Select All, then the selection count follows.
            try E2EAccessibilityControl.pressCheckingEffect("library.selectAll", in: content, context)
            context.check(
                "Select All selects every listed capture",
                await E2EWait.until { model.selection.count == model.items.count }, "\(model.selection.count)")

            // Organize Now: a preview first, one Undo step after.
            try E2EAccessibilityControl.pressCheckingEffect("library.organize", in: content, context)
            context.check("Organize Now shows a preview", await E2EWait.until { model.organizePlan != nil })
            let plan = model.organizePlan ?? []
            context.check(
                "the preview files only the indexed unfiled captures, never the symlink's entry",
                plan.map(\.item.filename).sorted() == ["Notes-1.png", "Notes-2.png"]
                    && plan.allSatisfy { $0.folderName == "Notes" }, plan.map(\.id).joined(separator: ","))
            context.check("nothing moved before confirming", pngs(in: root).contains("Notes-1.png"))
            // SwiftUI attaches the sheet on a later run-loop turn.
            _ = await E2EWait.until(timeout: .seconds(5)) { window.attachedSheet?.contentView != nil }
            if let sheet = window.attachedSheet?.contentView {
                await E2ESnapshot.settle(sheet)
                context.snapshot(sheet, shot: "library-organize")
                try E2EAccessibilityControl.pressCheckingEffect("library.organize.confirm", in: sheet, context)
            } else {
                context.check("the preview is a sheet on the library window", false)
                await model.confirmOrganize()
            }
            context.check(
                "confirming moves them into the app folder",
                await E2EWait.until { pngs(in: root.appendingPathComponent("Notes")).count == 2 })
            context.check(
                "the organize step is undoable once the sheet closes",
                await E2EWait.until { model.canUndo && window.attachedSheet == nil })
            await E2ESnapshot.settle(content)
            try E2EAccessibilityControl.pressCheckingEffect("library.undo", in: content, context)
            context.check(
                "Undo puts them back unfiled",
                await E2EWait.until { pngs(in: root).contains("Notes-1.png") && pngs(in: root).contains("Notes-2.png") }
            )

            // Copy one capture: a fresh sanitized export to the run's private pasteboard.
            model.selection = ["Loose.png"]
            await E2ESnapshot.settle(content)
            try E2EAccessibilityControl.pressCheckingEffect("library.copy", in: content, context)
            context.check(
                "Copy exports through the pipeline to the pasteboard",
                await E2EWait.until { copyOutcome != nil } && copyOutcome == .copied
                    && harness.clipboard.writeCount == copiesBefore + 1, "\(String(describing: copyOutcome))")

            // Move to Trash, then Undo: the file goes to the run's Trash folder and comes back.
            try E2EAccessibilityControl.pressCheckingEffect("library.trash", in: content, context)
            context.check(
                "Move to Trash takes the capture out of the library",
                await E2EWait.until { !pngs(in: root).contains("Loose.png") })
            _ = await E2EWait.until { model.canUndo }
            await E2ESnapshot.settle(content)
            let binned = (FileManager.default.enumerator(atPath: trashBin.path)?.allObjects as? [String]) ?? []
            context.check(
                "it went to this run's Trash folder", binned.contains { $0.hasSuffix("/Loose.png") },
                binned.joined(separator: ","))
            try E2EAccessibilityControl.pressCheckingEffect("library.undo", in: content, context)
            context.check("Undo restores it", await E2EWait.until { pngs(in: root).contains("Loose.png") })

            // A new folder by name; a traversal name is refused with a message.
            await model.moveToNewFolder(model.items.filter { $0.filename == "Loose.png" }, named: "Design")
            context.check(
                "Move to a new folder creates it and moves the capture",
                pngs(in: root.appendingPathComponent("Design")) == ["Loose.png"])
            await model.moveToNewFolder(model.items.filter { $0.filename == "Loose.png" }, named: "../Escape")
            context.check(
                "a traversal folder name is refused and nothing leaves the library",
                model.lastFailure == .invalidFolderName
                    && pngs(in: root.appendingPathComponent("Design")) == ["Loose.png"]
                    && !FileManager.default.fileExists(atPath: work.appendingPathComponent("Escape").path))
            await E2ESnapshot.settle(content)
            context.snapshot(content, shot: "library-failure")
            model.viewMode = .grid
            await E2ESnapshot.settle(content, for: .milliseconds(400))
            context.snapshot(content, shot: "library-grid")
            context.check(
                "the planted secret outside the library is untouched",
                FileManager.default.fileExists(atPath: outside.appendingPathComponent("secret.png").path))
        }

        /// A mid-grey synthetic PNG, so the chrome measurement is not swayed by the image.
        private static func fixturePNG() throws -> Data {
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 100))
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor(white: 0.5, alpha: 1).cgColor
            return try E2ESnapshot.png(of: view, background: NSColor(white: 0.5, alpha: 1))
        }
    }
#endif
