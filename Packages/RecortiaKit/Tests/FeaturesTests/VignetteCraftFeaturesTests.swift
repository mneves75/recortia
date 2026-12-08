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

    @Test("LibraryModel stitchSelected stitches visible selected items and refuses filtered-out selections")
    func libraryStitchSelectedFlow() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-lib-model-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(
            CGContext(
                data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 128,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let img = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        try #require(CGImageDestinationFinalize(dest))
        let png = data as Data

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
