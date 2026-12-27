import CoreGraphics
import Domain
import Foundation
import ImageIO
import Testing

@testable import Features
@testable import MacPlatform

@Suite("Vignette Craft Features: ArrowFit, Draw-then-Type, Contrast Halo, Library Stitch")
@MainActor
struct VignetteCraftFeaturesTests {
    @Test("Arrow drags auto-straighten tiny jitter and fit freehand arcs in one Undo step")
    func arrowAutoStraightenAndFreehandFit() throws {
        let h = EditorHarness()
        defer { h.model.close() }
        let m = h.model
        m.selectTool(.arrow)

        m.pointerDown(at: Point(x: 20, y: 100))
        m.pointerDragged(to: Point(x: 100, y: 104))
        m.pointerUp(at: Point(x: 200, y: 100))
        guard case .arrow(_, _, let straightControl, _) = try #require(m.document.annotations.last).kind else {
            Issue.record("expected arrow")
            return
        }
        #expect(straightControl == nil)

        m.pointerDown(at: Point(x: 20, y: 160))
        m.pointerDragged(to: Point(x: 110, y: 205))
        m.pointerUp(at: Point(x: 200, y: 160))
        guard case .arrow(_, _, let fittedControl?, _) = try #require(m.document.annotations.last).kind else {
            Issue.record("expected curved fitted arrow")
            return
        }
        let bend = ArrowCurve.bend(start: Point(x: 20, y: 160), end: Point(x: 200, y: 160), control: fittedControl)
        #expect(bend.y > 195)

        // Holding Shift forces straight even after intermediate points.
        m.pointerDown(at: Point(x: 20, y: 240))
        m.pointerDragged(to: Point(x: 110, y: 290))
        m.pointerUp(at: Point(x: 200, y: 240), modifiers: [.shift])
        guard case .arrow(_, _, let shiftControl, _) = try #require(m.document.annotations.last).kind else {
            Issue.record("expected straight Shift arrow")
            return
        }
        #expect(shiftControl == nil)
    }

    @Test("Draw-then-Type attaches in-canvas text note for shapes and arrows and commits cleanly")
    func drawThenTypeWorkflow() throws {
        let h = EditorHarness()
        defer { h.model.close() }
        let m = h.model
        m.selectTool(.rectangle)
        h.drag((40, 40), (140, 90))
        #expect(m.beginNoteForSelection())
        #expect(m.textEditing != nil)
        m.commitTextEditing("Callout note")
        #expect(m.document.annotations.count == 2)
        guard case .text(let text) = try #require(m.document.annotations.last).kind else {
            Issue.record("expected attached text annotation")
            return
        }
        #expect(text.string == "Callout note")
        #expect(m.document.canvasRect.contains(text.origin))

        // Selecting a text annotation refuses beginNoteForSelection (Return edits text instead).
        #expect(!m.beginNoteForSelection())
    }

    @Test("setContrastOutline toggles selected annotations in one Undo step and updates future style")
    func contrastOutlineUndoAndDefault() throws {
        let h = EditorHarness()
        defer { h.model.close() }
        let m = h.model
        m.selectTool(.rectangle)
        h.drag((20, 20), (100, 80))
        #expect(!m.style.contrastOutline)
        m.setContrastOutline(true)
        #expect(m.style.contrastOutline)
        #expect(m.document.annotations.first?.style.hasContrastOutline == true)
        m.undo()
        #expect(m.document.annotations.first?.style.hasContrastOutline == false)
    }

    private func makeLibraryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("Visible action targets equal the ordered intersection after every filter and selection transition")
    func librarySelectionTransitions() throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for url in [
            root.appendingPathComponent("a.png"), folder.appendingPathComponent("b.png"),
            folder.appendingPathComponent("c.png"),
        ] {
            try Data([1]).write(to: url)
        }
        let model = LibraryModel()
        model.reload(root: root)
        try #require(model.items.count == 3)
        #expect(model.unfiledCount == 1)
        #expect(model.folders.map(\.count) == [2])
        for mask in 0..<8 {
            model.selection = Set(
                model.items.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element.id : nil })
            for folder in [nil, "", "Notes", "missing"] as [String?] {
                model.selectedFolder = folder
                for (query, matches) in [
                    (" A.PnG ", ["a.png"]), ("NOTES", ["b.png", "c.png"]), (" ", ["a.png", "b.png", "c.png"]),
                    ("zzz", []),
                ] {
                    model.searchQuery = query
                    let visible = model.items.filter {
                        matches.contains($0.filename) && (folder == nil || folder == ($0.folderName ?? ""))
                    }
                    #expect(model.filteredItems == visible)
                    #expect(model.selectedItems == visible.filter { model.selection.contains($0.id) })
                }
            }
        }
        model.reload(root: nil)
        #expect(model.folders.isEmpty && model.unfiledCount == 0)
        #expect(model.filteredItems.isEmpty && model.selectedItems.isEmpty)
    }

    @Test(
        "Measure repeated Library reads",
        .enabled(if: ProcessInfo.processInfo.environment["RECORTIA_LIBRARY_BENCH"] == "1"))
    func libraryReadBenchmark() throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<1000 {
            let folder = root.appendingPathComponent("Group-\(i % 10)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("capture-\(i).png"))
        }
        let model = LibraryModel()
        model.reload(root: root)
        try #require(model.items.count == 1000)
        model.searchQuery = "CAPTURE"
        model.selection = Set(model.items.prefix(2).map(\.id))
        for _ in 0..<5 {
            var total = 0
            let time = ContinuousClock().measure {
                for _ in 0..<100 {
                    total += model.folders.count + model.filteredItems.count + model.selectedItems.count
                }
            }
            #expect(total == 101200)
            print("Library 100 reads: \(time)")
        }
    }

    @Test("Refresh preserves only unchanged selections", arguments: [false, true])
    func libraryRefreshIdentity(replace: Bool) throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.png")
        try Data([1]).write(to: file)
        let model = LibraryModel()
        model.reload(root: root)
        let id = try #require(model.items.first?.id)
        model.toggleSelection(id, extending: false)
        if replace { try Data([2]).write(to: file, options: .atomic) }
        model.reload(root: root)
        let row = try #require(model.items.first { $0.relativePath == "a.png" })
        if replace {
            #expect(row.id != id)
            #expect(model.selection.isEmpty)
        } else {
            #expect(row.id == id)
            #expect(model.selectedItems == [row])
        }
    }

    @Test("An unreadable Library root clears stale rows and filters")
    func libraryRootTransitionFailure() throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("a.png"))
        let model = LibraryModel()
        model.reload(root: root)
        let item = try #require(model.items.first)
        model.toggleSelection(item.id, extending: false)
        model.searchQuery = "a"
        model.selectedFolder = "Notes"
        model.reload(root: root.appendingPathComponent("missing", isDirectory: true))
        #expect(model.lastError != nil)
        #expect(model.items.isEmpty)
        #expect(model.selection.isEmpty)
        #expect(model.searchQuery.isEmpty)
        #expect(model.selectedFolder == nil)
    }

    @Test(
        "Changing the Library folder forgets the previous folder's Trash history",
        arguments: ["disconnect", "refresh", "undo"])
    func libraryRootTransition(action: String) throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("a.png"))
        let model = LibraryModel()
        model.reload(root: root)
        let item = try #require(model.items.first)
        model.trashItems([item], in: root)
        let batch = try #require(model.undoStack.last)
        let original = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.moveItem(at: root, to: original)
        defer { try? FileManager.default.removeItem(at: original) }
        model.undoLastTrash(in: root)
        #expect(model.lastError != nil)
        #expect(model.canUndoTrash)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        switch action {
        case "disconnect": model.reload(root: nil)
        case "refresh": model.reload(root: root)
        default: model.undoLastTrash(in: root)
        }
        #expect(!model.canUndoTrash)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.png").path))
        #expect(try LibraryStore().restore(batch, in: original).isEmpty)
        #expect(try Data(contentsOf: original.appendingPathComponent("a.png")) == Data([1]))
    }

    @Test("Partial Trash records undo batch and keeps trashFailed error after reload")
    func libraryPartialTrashPreservesUndoAndError() throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("good.png"))
        let model = LibraryModel()
        model.reload(root: root)
        let good = try #require(model.items.first)
        let hostile = LibraryItem(
            relativePath: "../escape.png", filename: "escape.png", folderName: nil, createdAt: Date(), byteCount: 3)

        model.trashItems([good, hostile], in: root)
        #expect(model.lastError == .trashFailed)
        #expect(model.items.isEmpty)
        #expect(model.undoStack.count == 1)

        model.undoLastTrash(in: root)
        #expect(model.lastError == nil)
        #expect(model.items.map(\.filename) == ["good.png"])
    }

    // Failure mode: the list was read when the window opened, so an action on a row reached
    // whatever file had that name by then.
    @Test("A file that replaced a listed capture is neither trashed nor exported")
    func libraryActionsSkipReplacedFiles() async throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.png")
        try libraryPNG().write(to: file)
        let model = LibraryModel()
        model.reload(root: root)
        let listed = try #require(model.items.first)
        // Another app's attribute on the same file changes nothing the person saw.
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let pdf = root.appendingPathComponent("out.pdf")
        #expect(await model.exportPDF([listed], in: root, to: pdf))

        let replacement = try libraryPNG(width: 40)
        try FileManager.default.removeItem(at: file)
        try replacement.write(to: file)
        try FileManager.default.removeItem(at: pdf)
        #expect(await model.exportPDF([listed], in: root, to: pdf) == false)
        #expect(model.lastError == .filesChanged)
        #expect(!FileManager.default.fileExists(atPath: pdf.path))
        model.trashItems([listed], in: root)
        #expect(model.lastError == .filesChanged && !model.canUndoTrash)
        #expect(try Data(contentsOf: file) == replacement)
    }

    @Test("Undo keeps a capture whose name is taken, and restores it once the name is free")
    func libraryUndoKeepsBlockedCapture() throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let taken = root.appendingPathComponent("taken.png")
        try Data([1]).write(to: taken)
        try Data([2]).write(to: root.appendingPathComponent("free.png"))
        let model = LibraryModel()
        model.reload(root: root)
        model.trashItems(model.items, in: root)
        try Data([3]).write(to: taken)

        model.undoLastTrash(in: root)
        #expect(model.lastError == .restoreNameTaken && model.canUndoTrash)
        #expect(try Data(contentsOf: taken) == Data([3]))
        #expect(Set(model.items.map(\.filename)) == ["free.png", "taken.png"])

        try FileManager.default.removeItem(at: taken)
        model.undoLastTrash(in: root)
        #expect(model.lastError == nil && !model.canUndoTrash)
        #expect(try Data(contentsOf: taken) == Data([1]))
    }

    @Test("Undo leaves another file alone that has the capture's name in the Trash by then")
    func libraryUndoSkipsAnotherTrashedFile() throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = root.appendingPathComponent("a.png")
        try Data([1]).write(to: capture)
        let model = LibraryModel()
        model.reload(root: root)
        model.trashItems(model.items, in: root)
        let trashed = try #require(model.undoStack.first?.first?.trashedURL)
        defer { try? FileManager.default.removeItem(at: trashed) }
        try Data([2]).write(to: trashed, options: .atomic)

        model.undoLastTrash(in: root)
        #expect(!FileManager.default.fileExists(atPath: capture.path) && !model.canUndoTrash)
        #expect(try Data(contentsOf: trashed) == Data([2]))
    }

    private func libraryPNG(width: Int = 32, height: Int = 24) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 4 * width,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        try #require(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @Test("An archive racing a deletion or a folder change settles on the files on disk")
    func libraryArchiveInterleavings() async throws {
        let root = try makeLibraryRoot()
        let other = try makeLibraryRoot()
        defer { for url in [root, other] { try? FileManager.default.removeItem(at: url) } }
        // The scan reads "a-…" first and is still busy with the rest when the deletion lands.
        for index in 0..<8 { try Data([1]).write(to: root.appendingPathComponent("a-\(index).png")) }
        for index in 0..<150 { try Data([1]).write(to: root.appendingPathComponent("old-\(index).png")) }
        let model = LibraryModel()
        model.reload(root: root)
        let kept = try #require(model.items.first { $0.filename == "old-0.png" })
        let png = try libraryPNG()
        func archive(_ name: String) -> Task<Bool, Never> {
            let snapshot = ShareSnapshot(
                documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 32, height: 24), bytes: png, filename: ExportName(literal: name))
            return Task { (try? await model.archive(snapshot, in: root, appName: nil, organizeByApp: false)) != nil }
        }
        func written(_ name: String) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) {
                try #require(ContinuousClock.now < deadline, "\(name) was not written")
                await Task.yield()
            }
        }
        for index in 0..<8 {
            let name = "new-\(index).png"
            let running = archive(name)
            try await written(name)
            try await Task.sleep(for: .microseconds(300 * index))
            // Removed directly, so the test never fills the person's Trash.
            try FileManager.default.removeItem(at: root.appendingPathComponent("a-\(index).png"))
            model.reload(root: root)
            #expect(await running.value)
            let onDisk = try LibraryStore().scan(root: root).map(\.relativePath)
            #expect(Set(model.items.map(\.relativePath)) == Set(onDisk), "attempt \(index)")
            #expect(model.items.contains(kept), "attempt \(index): an unchanged file kept its row")
        }
        let last = archive("last.png")
        try await written("last.png")
        model.reload(root: other)
        #expect(await last.value, "a write that started still finishes in the folder it started for")
        #expect(model.rootURL == other && model.items.isEmpty)
    }

    @Test("An archive into a new or replaced folder lists that folder and drops the old selection")
    func libraryArchiveAdoptsFolder() async throws {
        let root = try makeLibraryRoot()
        let moved = root.deletingLastPathComponent().appendingPathComponent("moved-\(UUID().uuidString)")
        defer { for url in [root, moved] { try? FileManager.default.removeItem(at: url) } }
        try Data([1]).write(to: root.appendingPathComponent("old.png"))
        let model = LibraryModel()
        let png = try libraryPNG()
        func archive(_ name: String) async -> Bool {
            let snapshot = ShareSnapshot(
                documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 32, height: 24), bytes: png, filename: ExportName(literal: name))
            return (try? await model.archive(snapshot, in: root, appName: nil, organizeByApp: false)) != nil
        }
        #expect(await archive("one.png"))
        #expect(Set(model.items.map(\.filename)) == ["old.png", "one.png"])

        let hostile = LibraryItem(
            relativePath: "../x.png", filename: "x.png", folderName: nil, createdAt: Date(), byteCount: 1)
        model.selection = Set(model.items.map(\.id))
        model.trashItems([hostile], in: root)
        #expect(model.lastError == .trashFailed)
        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        #expect(await archive("two.png"))
        #expect(model.items.map(\.filename) == ["two.png"])
        #expect(model.selection.isEmpty && model.lastError == nil)
    }

    @Test(
        "A cancelled or revoked archive writes nothing and lists the folder; a failed one says so",
        arguments: [true, false])
    func libraryArchiveStopped(cancels: Bool) async throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("old.png"))
        let model = LibraryModel()
        let snapshot = ShareSnapshot(
            documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
            pixelSize: PixelSize(width: 32, height: 24), bytes: try libraryPNG(), filename: ExportName(literal: "a.png")
        )
        let lease = ExportLease()
        let archive = Task {
            try await model.archive(snapshot, in: root, appName: nil, organizeByApp: false, lease: lease)
        }
        if cancels { archive.cancel() } else { lease.revoke() }
        await #expect(throws: LibraryStoreError.canceled) { try await archive.value }
        #expect(try LibraryStore().scan(root: root).map(\.filename) == ["old.png"])
        #expect(model.items.map(\.filename) == ["old.png"])
        try FileManager.default.removeItem(at: root)
        await #expect(throws: LibraryStoreError.invalidRoot) {
            try await model.archive(snapshot, in: root, appName: nil, organizeByApp: false)
        }
    }

    @Test("Library thumbnails share one decode and retire with their scan identity")
    func libraryThumbnailLifecycle() async throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.png")
        try libraryPNG(width: 1440, height: 900).write(to: file)
        let model = LibraryModel()
        model.reload(root: root)
        let row = try #require(model.items.first)
        async let one = model.loadThumbnail(for: row, in: root)
        async let two = model.loadThumbnail(for: row, in: root)
        let (first, second) = await (one, two)
        let image = try #require(first)
        #expect(image.width == 360)
        #expect(image === second)
        model.reload(root: root)
        let start = ContinuousClock.now
        var hits = 0
        for _ in 0..<20 {
            if await model.loadThumbnail(for: row, in: root) === image { hits += 1 }
        }
        if ProcessInfo.processInfo.environment["RECORTIA_LIBRARY_BENCH"] == "1" {
            print("Library 20 revisits: \(start.duration(to: .now)), hits \(hits)")
        }
        #expect(hits == 20)
        try libraryPNG().write(to: file, options: .atomic)
        model.reload(root: root)
        let replacement = try #require(model.items.first)
        #expect(await model.loadThumbnail(for: row, in: root) == nil)
        #expect(await model.loadThumbnail(for: replacement, in: root)?.width == 32)
        model.reload(root: nil)
        #expect(await model.loadThumbnail(for: replacement, in: root) == nil)
    }

    @Test("The thumbnail cache evicts the oldest image and retries failed decodes")
    func libraryThumbnailEviction() async throws {
        let root = try makeLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let png = try libraryPNG()
        for index in 0..<49 {
            try png.write(to: root.appendingPathComponent("\(index).png"))
        }
        let model = LibraryModel()
        model.reload(root: root)
        let row = try #require(model.items.first)
        let first = await model.loadThumbnail(for: row, in: root)
        try #require(first != nil)
        for other in model.items.dropFirst() {
            #expect(await model.loadThumbnail(for: other, in: root) != nil)
        }
        let url = model.fileURL(for: row, in: root)
        try Data().write(to: url)
        #expect(await model.loadThumbnail(for: row, in: root) == nil)
        try png.write(to: url)
        let retried = await model.loadThumbnail(for: row, in: root)
        #expect(retried != nil && retried !== first)
    }

    @Test("LibraryModel stitchSelected stitches visible selected items and refuses filtered-out selections")
    func libraryStitchSelectedFlow() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-lib-model-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let png = try libraryPNG()
        let store = LibraryStore()
        _ = try store.save(
            ShareSnapshot(
                documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 32, height: 24), bytes: png, filename: ExportName(literal: "a.png")),
            in: root, appName: "Notes", organizeByApp: true)
        _ = try store.save(
            ShareSnapshot(
                documentID: DocumentID(), revision: 2, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 32, height: 24), bytes: png, filename: ExportName(literal: "b.png")),
            in: root, appName: "Mail", organizeByApp: true)

        let model = LibraryModel()
        model.reload(root: root)
        let firstItem = try #require(model.items.first { $0.folderName == "Notes" })
        let secondItem = try #require(model.items.first { $0.folderName == "Mail" })
        model.toggleSelection(firstItem.id, extending: true)
        model.toggleSelection(secondItem.id, extending: true)
        #expect(model.canStitchSelection)

        model.selectedFolder = "Notes"
        #expect(model.selectedItems.count == 1)
        #expect(!model.canStitchSelection)

        model.selectedFolder = nil
        #expect(model.canStitchSelection)
        let out = root.appendingPathComponent("out.png")
        let ok = await model.stitchSelected(model.selectedItems, in: root, to: out)
        #expect(ok)
        #expect(FileManager.default.fileExists(atPath: out.path))
    }
}
