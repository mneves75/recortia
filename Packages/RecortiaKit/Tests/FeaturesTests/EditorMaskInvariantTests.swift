import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Features

// Failure modes (FR-06, RED-04): an edit that is not an effective move or resize of a mask moves
// its box or drops what it hides, so the export shows the secret. A box moves only when the person
// moves that mask. Every case checks the exported pixels, not only the model.
@Suite("Secure masks keep their secret covered through geometry edits (RED-04)")
@MainActor
struct EditorMaskInvariantTests {
    private static let secret = FixtureRect(x: 10, y: 10, width: 20, height: 20)

    /// A mask over the secret at (10, 10)–(30, 30), its layer then moved 100 px right.
    private func maskWithMovedLayer() async throws -> (SecretExport, MaskID, LayerID) {
        let fixture = try await SecretExport(secret: Self.secret)
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((10, 10), (30, 30))
        let maskID = try #require(m.document.masks.first).id
        let layerID = try #require(m.document.layers.first).id
        m.selectTool(.select)
        m.setFrame(Rect(x: 100, y: 0, width: 400, height: 300), for: .layer(layerID))
        return (fixture, maskID, layerID)
    }

    private func secretCovered(_ fixture: SecretExport, at x: Int) async throws -> Int {
        fixture.secretPixels(in: try await fixture.exported(), FixtureRect(x: x, y: 10, width: 20, height: 20))
    }

    // MARK: R1–R3 a layer edit never moves a box or drops protection

    @Test("Dragging a layer leaves the box in place and the secret filled where the layer now is")
    func layerDragLeavesBox() async throws {
        let fixture = try await SecretExport(secret: Self.secret)
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((10, 10), (30, 30))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.select)
        m.clearSelection()
        h.drag((200, 200), (300, 200))
        #expect(m.document.layers.first?.placement.translation == Point(x: 100, y: 0))
        #expect(m.document.masks == [mask])
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels) == 0)
        #expect(fixture.uncoveredPixels(in: pixels, FixtureRect(x: 10, y: 10, width: 20, height: 20)) == 0)
        #expect(fixture.uncoveredPixels(in: pixels, FixtureRect(x: 110, y: 10, width: 20, height: 20)) == 0)
    }

    @Test("Moving layers does not change what a box hides on a pasted image (paired export, R4-02)")
    func boxKeepsLateCoverage() async throws {
        let box = FixtureRect(x: 100, y: 100, width: 20, height: 20)
        var exports: [[DecodedPixels]] = []
        for green: UInt8 in [0, 200] {
            let fixture = try await SecretExport(secret: box)
            let h = fixture.harness
            let m = h.model
            m.selectTool(.redact)
            h.drag((100, 100), (120, 120))
            let a = try #require(m.document.layers.first).id
            let b = try await fixture.addLayer(secrets: [box], green: green)
            m.selectTool(.select)
            var run = [try await fixture.exported()]
            m.setFrame(Rect(x: 50, y: 0, width: 400, height: 300), for: .layer(a))
            run.append(try await fixture.exported())
            m.setFrame(Rect(x: 50, y: 0, width: 400, height: 300), for: .layer(b))
            run.append(try await fixture.exported())
            #expect(run.allSatisfy { fixture.secretPixels(in: $0) == 0 })
            exports.append(run)
        }
        #expect(exports[0][0] == exports[1][0], "the variants differ only inside the box")
        #expect(exports[0][1] == exports[1][1], "moving A must not uncover B inside the box")
        #expect(exports[0][2] == exports[1][2], "moving B off the box must keep its pixels filled")
    }

    @Test("Moving the image out from under a box keeps a stationary object in the box covered (R4-03)")
    func boxKeepsStationaryObject() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 20, y: 20, width: 10, height: 10))
        let h = fixture.harness
        let m = h.model
        m.setFillColor(.yellow)
        m.selectTool(.rectangle)
        h.drag((40, 20), (100, 40))
        m.selectTool(.redact)
        h.drag((10, 10), (180, 60))
        let layer = try #require(m.document.layers.first).id
        m.selectTool(.select)
        m.setFrame(Rect(x: 200, y: 0, width: 400, height: 300), for: .layer(layer))
        let pixels = try await fixture.exported()
        #expect(fixture.uncoveredPixels(in: pixels, FixtureRect(x: 10, y: 10, width: 170, height: 50)) == 0)
        #expect(fixture.secretPixels(in: pixels, FixtureRect(x: 200, y: 0, width: 200, height: 100)) == 0)
    }

    @Test("Moving a box keeps the protection of pixels its layer already carried away (R3)")
    func explicitMoveKeepsDisplaced() async throws {
        let (fixture, maskID, _) = try await maskWithMovedLayer()
        let m = fixture.harness.model
        #expect(m.document.masks.first?.outputRect == Rect(x: 10, y: 10, width: 20, height: 20))
        #expect(try await secretCovered(fixture, at: 110) == 0)
        m.select(.mask(maskID))
        fixture.harness.drag((20, 20), (60, 20))
        #expect(m.document.masks.first?.outputRect == Rect(x: 50, y: 10, width: 20, height: 20))
        #expect(try await secretCovered(fixture, at: 110) == 0)
    }

    @Test("Moving a box off an image keeps a moved copy of that image's secret covered (R3, per layer)")
    func explicitMoveKeepsCopyCovered() async throws {
        let fixture = try await SecretExport(secret: Self.secret)
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((10, 10), (30, 30))
        let mask = try #require(m.document.masks.first).id
        let original = try #require(m.document.layers.first).id
        m.selectTool(.select)
        m.setSelection([.layer(original)])
        m.duplicateSelection()
        let copy = try #require(m.document.layers.last).id
        m.setFrame(Rect(x: 200, y: 0, width: 400, height: 300), for: .layer(copy))
        m.select(.mask(mask))
        h.drag((20, 20), (100, 20))
        #expect(m.document.masks.first?.outputRect == Rect(x: 90, y: 10, width: 20, height: 20))
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels, FixtureRect(x: 210, y: 10, width: 20, height: 20)) == 0)
    }

    @Test(
        "Moving a box off its image keeps pixels a layer edit partly carried out of it covered (F-01)",
        arguments: ["nudge", "duplicate"])
    func explicitMoveKeepsPartlyDisplaced(edit: String) async throws {
        let fixture = try await SecretExport(secret: Self.secret)
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((10, 10), (30, 30))
        let mask = try #require(m.document.masks.first).id
        let layer = try #require(m.document.layers.first).id
        m.selectTool(.select)
        m.setSelection([.layer(layer)])
        // The secret ends up partly outside the box: nudged to x=25, or a copy at (20, 20).
        if edit == "nudge" { m.nudgeSelection(dx: 15, dy: 0) } else { m.duplicateSelection() }
        m.setFrame(Rect(x: 100, y: 100, width: 20, height: 20), for: .mask(mask))
        #expect(m.document.masks.first?.outputRect == Rect(x: 100, y: 100, width: 20, height: 20))
        #expect(fixture.secretPixels(in: try await fixture.exported()) == 0)
    }

    @Test("Deleting a layer keeps a box's protection on another layer of the same image (F-02)")
    func deleteKeepsSharedAssetCovered() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 300, y: 250, width: 10, height: 10))
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let b1 = try await fixture.addLayer(
            width: 50, height: 50, secrets: [FixtureRect(x: 10, y: 10, width: 20, height: 20)])
        m.selectTool(.select)
        m.setSelection([.layer(b1)])
        m.duplicateSelection()
        m.setFrame(Rect(x: 90, y: 90, width: 50, height: 50), for: .layer(b1))
        // B2's copy of the secret at (20, 20) is hidden because B1's is under the box.
        let copy = FixtureRect(x: 20, y: 20, width: 20, height: 20)
        #expect(fixture.secretPixels(in: try await fixture.exported(), copy) == 0)
        m.setSelection([.layer(b1)])
        m.deleteSelection()
        #expect(m.document.layers.count == 2)
        #expect(fixture.secretPixels(in: try await fixture.exported(), copy) == 0)
    }

    @Test("Align moves a selected layer and its selected mask once, from the same starting document (R4-01)")
    func alignResolvesFromOneSnapshot() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 0, y: 100, width: 20, height: 20))
        let h = fixture.harness
        let m = h.model
        let layer = try #require(m.document.layers.first).id
        m.setFrame(Rect(x: 100, y: 0, width: 400, height: 300), for: .layer(layer))
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first).id
        m.setFillColor(.yellow)
        m.selectTool(.rectangle)
        h.drag((0, 200), (40, 240))
        let rectangle = try #require(m.document.annotations.first).id
        m.selectTool(.select)
        m.setSelection([.layer(layer), .mask(mask), .annotation(rectangle)])
        m.align(.left)
        #expect(m.document.layers.first?.placement.translation == .zero)
        #expect(m.document.masks.first?.outputRect == Rect(x: 0, y: 100, width: 20, height: 20))
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels, FixtureRect(x: 0, y: 100, width: 120, height: 20)) == 0)
    }

    // MARK: R5 mixed mask and layer edits keep every mask's coverage

    /// Runs `scenario` on two documents whose only difference is the color of a secret that lies,
    /// unbound, under a mask at (100, 100)–(120, 120) on a layer above the bottom image (protected
    /// only by the box at render time), and returns both exports. A leak shows as a difference,
    /// even where resampling blends the secret's color. `rectangle` is drawn before the layer is
    /// placed, so the layer's placement is the last edit before the scenario.
    private func pairedLateCovered(
        layer size: (Int, Int), secret: FixtureRect, frame: Rect<DocumentSpace>?,
        rectangle: Rect<DocumentSpace>?,
        _ scenario: (EditorHarness, LayerID, MaskID, AnnotationID?) async throws -> Void
    ) async throws -> [DecodedPixels] {
        var exports: [DecodedPixels] = []
        for green: UInt8 in [0, 200] {
            let fixture = try await SecretExport(secrets: [])
            let h = fixture.harness
            let m = h.model
            m.setStrokeColor(.yellow)
            m.setFillColor(.yellow)
            m.selectTool(.redact)
            h.drag((100, 100), (120, 120))
            let mask = try #require(m.document.masks.first).id
            var annotation: AnnotationID?
            if let rectangle {
                m.selectTool(.rectangle)
                h.drag((rectangle.minX, rectangle.minY), (rectangle.maxX, rectangle.maxY))
                annotation = m.document.annotations.first?.id
            }
            let layer = try await fixture.addLayer(width: size.0, height: size.1, secrets: [secret], green: green)
            m.selectTool(.select)
            if let frame { m.setFrame(frame, for: .layer(layer)) }
            try await scenario(h, layer, mask, annotation)
            let pixels = try await fixture.exported()
            #expect(fixture.secretPixels(in: pixels) == 0)
            exports.append(pixels)
        }
        return exports
    }

    @Test("Align of a layer, an unmoved mask and a rectangle keeps the layer's covered secret hidden (R5-01 a)")
    func alignWithUnmovedMask() async throws {
        let exports = try await pairedLateCovered(
            layer: (120, 50), secret: FixtureRect(x: 100, y: 0, width: 20, height: 20),
            frame: Rect(x: 0, y: 100, width: 120, height: 50), rectangle: Rect(x: 200, y: 100, width: 20, height: 20)
        ) { h, layer, mask, rectangle in
            let m = h.model
            m.setSelection([.layer(layer), .mask(mask), .annotation(try #require(rectangle))])
            m.align(.horizontalCenter)
            #expect(m.document.masks.first?.outputRect == Rect(x: 100, y: 100, width: 20, height: 20))
            #expect(m.document.layers.last?.placement.translation.x == 50)
        }
        #expect(exports[0] == exports[1])
    }

    @Test(
        "Sub-pixel moves of a layer with its mask keep the layer's covered secret hidden (R5-01 b)",
        arguments: ["nudge", "zoomed drag"])
    func subPixelMixedMove(kind: String) async throws {
        let exports = try await pairedLateCovered(
            layer: (400, 300), secret: FixtureRect(x: 100, y: 100, width: 20, height: 20), frame: nil, rectangle: nil
        ) { h, layer, mask, _ in
            let m = h.model
            m.setSelection([.layer(layer), .mask(mask)])
            m.setZoom(8)
            for _ in 0..<3 {
                if kind == "nudge" {
                    m.nudgeSelection(dx: 0.45, dy: 0)
                } else {
                    let a = m.viewport.viewPoint(Point(x: 50, y: 50))
                    h.dragInView(a, Point(x: a.x + 3.6, y: a.y), steps: 1, modifiers: [.command])
                }
            }
            #expect((m.document.layers.last?.placement.translation.x ?? 0) > 1.3)
        }
        #expect(exports[0] == exports[1])
    }

    @Test("Align moving a layer and its mask by different amounts keeps the covered secret hidden (R5-01 c)")
    func divergentAlign() async throws {
        let exports = try await pairedLateCovered(
            layer: (200, 100), secret: FixtureRect(x: 100, y: 0, width: 20, height: 20),
            frame: Rect(x: 0, y: 100, width: 200, height: 100), rectangle: Rect(x: 300, y: 100, width: 20, height: 20)
        ) { h, layer, mask, rectangle in
            let m = h.model
            m.setSelection([.layer(layer), .mask(mask), .annotation(try #require(rectangle))])
            m.align(.right)
            #expect(m.document.layers.last?.placement.translation.x == 120)
        }
        #expect(exports[0] == exports[1])
    }

    @Test(
        "Moving a box off a scaled image keeps a sub-source-pixel shift of its secret covered (R5-02)",
        arguments: ["scale 2, nudge", "scale 16, duplicate"])
    func explicitMoveExactFootprint(kind: String) async throws {
        let scale = kind.hasPrefix("scale 2") ? 2.0 : 16.0
        let secret =
            scale == 2 ? FixtureRect(x: 5, y: 5, width: 10, height: 10) : FixtureRect(x: 2, y: 2, width: 4, height: 4)
        let fixture = try await SecretExport(width: 200, height: 150, secrets: [secret])
        let h = fixture.harness
        let m = h.model
        let layer = try #require(m.document.layers.first).id
        m.setLayerScale(scale, for: layer)
        let box = Double(secret.x) * scale, side = Double(secret.width) * scale
        m.selectTool(.redact)
        h.drag((box, box), (box + side, box + side))
        let mask = try #require(m.document.masks.first).id
        m.selectTool(.select)
        m.setSelection([.layer(layer)])
        if scale == 2 { m.nudgeSelection(dx: 1, dy: 0) } else { m.duplicateSelection() }
        m.setFrame(Rect(x: 170, y: 120, width: 20, height: 20), for: .mask(mask))
        #expect(m.document.masks.first?.outputRect == Rect(x: 170, y: 120, width: 20, height: 20))
        #expect(fixture.secretPixels(in: try await fixture.exported()) == 0)
    }

    @Test("A secret pushed under a box's off-canvas strip stays hidden after the box moves (R6-01)")
    func explicitMoveOffCanvasStrip() async throws {
        let fixture = try await SecretExport(secrets: [FixtureRect(x: 0, y: 10, width: 10, height: 20)])
        let h = fixture.harness
        let m = h.model
        let layer = try #require(m.document.layers.first).id
        m.selectTool(.redact)
        h.drag((0, 10), (20, 30))
        let mask = try #require(m.document.masks.first).id
        m.selectTool(.select)
        m.setSelection([.mask(mask)])
        m.nudgeSelection(dx: -10, dy: 0)
        m.setSelection([.layer(layer)])
        m.nudgeSelection(dx: -10, dy: 0)
        m.setFrame(Rect(x: 100, y: 10, width: 20, height: 20), for: .mask(mask))
        m.fitCanvasToContent()
        #expect(m.document.canvasSize.width == 410)
        #expect(fixture.secretPixels(in: try await fixture.exported()) == 0)
    }

    /// T1 security 3A: containment had a 1e-9 tolerance toward release, so a layer edit that carried
    /// a bound edge out of the box by less than that let the next explicit move drop the binding.
    @Test(
        "A layer displaced out of a box by a sub-nanopixel keeps its secret covered after the box moves (3A)",
        arguments: [-5e-10, 5e-10])
    func subPixelDisplacementKeepsBinding(offset: Double) async throws {
        let fixture = try await SecretExport(secret: Self.secret)
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((10, 10), (30, 30))
        let maskID = try #require(m.document.masks.first).id
        let layerID = try #require(m.document.layers.first).id
        let assetID = try #require(m.document.layers.first).assetID
        m.selectTool(.select)
        m.setFrame(Rect(x: offset, y: 0, width: 400, height: 300), for: .layer(layerID))
        let translation = try #require(m.document.layers.first).placement.translation.x
        #expect(translation != 0 && abs(translation) < 1e-9, "the layer moved by less than 1e-9")
        m.setFrame(Rect(x: 200, y: 200, width: 20, height: 20), for: .mask(maskID))
        let mask = try #require(m.document.masks.first)
        #expect(mask.outputRect == Rect(x: 200, y: 200, width: 20, height: 20))
        #expect(mask.sourceRegions[assetID]?.contains(PixelRect(x: 10, y: 10, width: 20, height: 20)) == true)
        let exposed = try await secretCovered(fixture, at: 10)
        #expect(exposed == 0)
    }

    @Test("A redaction added while Output Preview is on does nothing (R5-03)")
    func redactionRefusedInPreview() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 100, y: 100, width: 20, height: 20))
        let m = fixture.harness.model
        m.setShowsOutputPreview(true)
        let before = m.document
        #expect(m.addRedaction(covering: Rect(x: 100, y: 100, width: 20, height: 20)) == nil)
        #expect(m.document == before)
    }

    // MARK: I2 only an effective move or resize re-binds

    @Test("A stationary handle click at 12.5 % zoom leaves the mask, history and export untouched")
    func stationaryHandleClickAtLowZoom() async throws {
        let (fixture, maskID, _) = try await maskWithMovedLayer()
        let m = fixture.harness.model
        m.setZoom(0.125)
        #expect(m.viewport.documentLength(4) == 32, "the resize minimum exceeds the 20 px mask")
        m.select(.mask(maskID))
        let mask = try #require(m.document.masks.first)
        let history = m.session.undoCount
        let before = try await fixture.exported()
        let corner = Point<DocumentSpace>(x: mask.outputRect.minX, y: mask.outputRect.minY)
        m.pointerDown(at: corner)
        m.pointerUp(at: corner)
        #expect(m.document.masks.first == mask)
        #expect(m.session.undoCount == history)
        #expect(try await fixture.exported() == before)
    }

    @Test(
        "A handle drag that returns to its start leaves the mask, history and export untouched",
        arguments: [1.0, 0.125])
    func dragOutAndBack(zoom: Double) async throws {
        let (fixture, maskID, _) = try await maskWithMovedLayer()
        let m = fixture.harness.model
        m.setZoom(zoom)
        m.select(.mask(maskID))
        let mask = try #require(m.document.masks.first)
        let history = m.session.undoCount
        let before = try await fixture.exported()
        let grab = Point<DocumentSpace>(x: mask.outputRect.maxX - 4, y: mask.outputRect.midY)
        m.pointerDown(at: grab)
        m.pointerDragged(to: Point(x: grab.x + 100, y: grab.y))
        m.pointerDragged(to: grab)
        m.pointerUp(at: grab)
        #expect(m.document.masks.first == mask)
        #expect(m.session.undoCount == history)
        #expect(try await fixture.exported() == before)
    }

    @Test("A mask moved alone re-links to what is under its new place")
    func explicitMoveRebinds() async throws {
        let fixture = try await SecretExport(secret: Self.secret)
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((10, 10), (30, 30))
        m.selectTool(.select)
        h.drag((20, 20), (70, 20))
        let assetID = try #require(m.document.layers.first?.assetID)
        #expect(m.document.masks.first?.sourceRegions[assetID] == [PixelRect(x: 60, y: 10, width: 20, height: 20)])
        #expect(try await secretCovered(fixture, at: 10) == 400, "the person moved the mask off the secret")
    }

    // MARK: I3 the tolerance band only selects

    @Test("Beside a selected mask's handle, a drag on magnifier pixels moves the magnifier")
    func handleBandYieldsToMagnifier() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 100, y: 100, width: 20, height: 20))
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.magnifier)
        h.drag((300, 200), (330, 220))
        let magnifier = try #require(m.document.callouts.first).id
        m.setFrame(Rect(x: 118, y: 100, width: 60, height: 40), for: .callout(magnifier))
        m.selectTool(.select)
        m.select(.mask(mask.id))
        // (125, 110) is 5 pt from the right handle's center: inside its hit radius, outside its square.
        h.drag((125, 110), (115, 110), modifiers: [.command])
        #expect(m.document.masks.first == mask)
        #expect(m.frame(of: .callout(magnifier))?.minX == 108)
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels, FixtureRect(x: 100, y: 100, width: 20, height: 20)) == 0)
    }

    @Test(
        "A mask handle grabs exactly on the square the canvas draws, in both contrast modes", arguments: [false, true])
    func handleHitMatchesDrawnSquare(increasedContrast: Bool) throws {
        let h = EditorHarness()
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.select)
        m.select(.mask(mask.id))
        m.handlesDrawnWithIncreasedContrast = increasedContrast
        let side = EditorModel.handleSquareSide(increasedContrast: increasedContrast)
        #expect(side == (increasedContrast ? 10 : 8))
        #expect(EditorModel.handleLineWidth(increasedContrast: increasedContrast) == (increasedContrast ? 2 : 1))
        // 5.5 pt right of the right handle's center: inside the 12 pt painted square (10 plus a
        // 2 pt stroke), outside the 9 pt one. Outside it the press drags the image, not the mask.
        h.drag((125.5, 110), (135.5, 110))
        let width = try #require(m.document.masks.first).outputRect.width
        #expect(width == (increasedContrast ? 30 : 20))
    }

    @Test("A drag on a rectangle beside a mask moves the rectangle; the band never moves the mask")
    func bandYieldsToAnnotation() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 100, y: 100, width: 20, height: 20))
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first)
        m.setFillColor(.yellow)
        m.selectTool(.rectangle)
        h.drag((122, 100), (160, 130))
        let rectangle = try #require(m.document.annotations.first).id
        m.selectTool(.select)
        m.clearSelection()
        h.drag((122, 110), (137, 110))
        #expect(m.document.masks.first == mask)
        #expect(m.frame(of: .annotation(rectangle))?.minX ?? 0 > 130)

        // Over the image, the image's own pixels win over the band (R4-07): the drag moves the
        // image, the box stays, and the moved secret stays filled.
        m.clearSelection()
        h.drag((110, 122), (110, 140))
        #expect(m.selection == [.layer(try #require(m.document.layers.first).id)])
        #expect(m.document.masks.first?.outputRect == mask.outputRect)
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels, FixtureRect(x: 100, y: 100, width: 20, height: 40)) == 0)
        #expect(fixture.uncoveredPixels(in: pixels, FixtureRect(x: 100, y: 100, width: 20, height: 20)) == 0)
    }

    @Test("A drag on visible image pixels beside a mask moves the image, and a nudge then moves the image too")
    func bandYieldsToImage() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 100, y: 100, width: 20, height: 20))
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first)
        let layer = try #require(m.document.layers.first).id
        m.selectTool(.select)
        m.clearSelection()
        h.drag((122, 110), (137, 110))
        #expect(m.selection == [.layer(layer)])
        m.nudgeSelection(dx: 1, dy: 0)
        #expect(m.document.layers.first?.placement.translation == Point(x: 16, y: 0))
        #expect(m.document.masks.first?.outputRect == mask.outputRect)
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels) == 0)
        #expect(fixture.uncoveredPixels(in: pixels, FixtureRect(x: 100, y: 100, width: 20, height: 20)) == 0)
    }

    /// Guards band-only selection off the image. It is not a reproducer: band selection off the
    /// image already worked at ecdda1f; `bandYieldsToImage` reproduces R4-07.
    @Test("Off the image, a mask's tolerance band selects the mask without moving it")
    func bandOffImageOnlySelects() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 360, y: 260, width: 40, height: 40))
        let h = fixture.harness
        let m = h.model
        let layer = try #require(m.document.layers.first).id
        m.setFrame(Rect(x: 0, y: 0, width: 200, height: 150), for: .layer(layer))
        m.selectTool(.redact)
        h.drag((180, 130), (200, 150))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.select)
        m.clearSelection()
        // (190, 152) is in the band below the box and off the scaled image.
        h.drag((190, 152), (190, 180))
        #expect(m.selection == [.mask(mask.id)])
        #expect(m.document.masks.first == mask)
        // The scaled secret lies exactly under the box at (180, 130).
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels) == 0)
        #expect(fixture.uncoveredPixels(in: pixels, FixtureRect(x: 180, y: 130, width: 20, height: 20)) == 0)
    }

    @Test("While Show Output Preview hides handles, a drag on a hidden handle changes nothing")
    func outputPreviewDisablesHandles() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 100, y: 100, width: 20, height: 20))
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.select)
        m.select(.mask(mask.id))
        m.setShowsOutputPreview(true)
        #expect(m.selectionHandles.isEmpty)
        let before = m.document
        h.drag((123, 110), (113, 110))
        h.drag((110, 110), (150, 110))
        #expect(m.document == before)
        #expect(fixture.secretPixels(in: try await fixture.exported()) == 0)
        // Entering the preview mid-drag abandons the drag.
        m.setShowsOutputPreview(false)
        m.select(.mask(mask.id))
        m.pointerDown(at: Point(x: 110, y: 110))
        m.pointerDragged(to: Point(x: 150, y: 110))
        m.setShowsOutputPreview(true)
        m.pointerUp(at: Point(x: 150, y: 110))
        #expect(m.document == before)
        let pixels = try await fixture.exported()
        #expect(fixture.secretPixels(in: pixels) == 0)
        #expect(fixture.uncoveredPixels(in: pixels, FixtureRect(x: 100, y: 100, width: 20, height: 20)) == 0)
    }

    @Test("Output Preview is read-only: entering it clears the selection, and Delete or a nudge does nothing (F-04)")
    func outputPreviewIsReadOnly() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 100, y: 100, width: 20, height: 20))
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.select)
        m.select(.mask(mask.id))
        m.setShowsOutputPreview(true)
        #expect(m.selection.isEmpty)
        let before = m.document
        h.click(110, 110)
        m.select(.mask(mask.id))
        m.setSelection([.mask(mask.id)])
        m.selectAll()
        #expect(m.selection.isEmpty)
        m.deleteSelection()
        m.nudgeSelection(dx: 10, dy: 0)
        m.setFrame(Rect(x: 110, y: 100, width: 20, height: 20), for: .mask(mask.id))
        #expect(m.document == before)
        m.undo()
        #expect(m.document == before, "Undo is a document change too")
        // Whole-image presentation settings select nothing and stay available in the preview.
        m.setPadding(10)
        m.setBackground(.solid(.yellow))
        m.setShadow(Presentation.Shadow())
        m.setCornerRadius(8)
        #expect(m.document.presentation.padding == 10 && m.document.presentation.cornerRadius == 8)
        #expect(m.document.presentation.shadow != nil && m.document.presentation.background == .solid(.yellow))
        #expect(m.document.masks == before.masks && m.document.layers == before.layers)
        let pixels = try await fixture.exported()
        #expect(pixels.width > 400 && pixels.height > 300, "the export shows the padding")
        // Mid top edge: inside the rounded corners, in the padding.
        let edge = pixels.pixel(x: pixels.width / 2, y: 1)
        #expect(edge.a == 255 && edge.r > 150 && edge.b < 60, "and the yellow background")
        #expect(fixture.secretPixels(in: pixels) == 0)
    }

    @Test("A stationary press while the canvas would pan is a click: the mask stays")
    func panDuringPressIsInert() async throws {
        let fixture = try await SecretExport(secret: FixtureRect(x: 100, y: 100, width: 20, height: 20))
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((100, 100), (120, 120))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.select)
        m.clearSelection()
        let press = Point<DocumentSpace>(x: 110, y: 110)
        let screen = m.viewport.viewPoint(press)
        m.pointerDown(at: press)
        m.pan(dx: 20, dy: 0)
        m.pointerUp(at: m.viewport.documentPoint(screen))
        #expect(m.document.masks.first == mask)
        #expect(fixture.secretPixels(in: try await fixture.exported()) == 0)
    }

    // MARK: I4 Undo during a gesture cancels only the gesture

    @Test("Undo during a mask drag cancels the drag and keeps the mask")
    func undoDuringDragKeepsMask() async throws {
        let fixture = try await SecretExport(secret: Self.secret)
        let h = fixture.harness
        let m = h.model
        m.selectTool(.redact)
        h.drag((10, 10), (30, 30))
        let mask = try #require(m.document.masks.first)
        m.selectTool(.select)
        let history = m.session.undoCount
        m.pointerDown(at: Point(x: 20, y: 20))
        m.pointerDragged(to: Point(x: 60, y: 20))
        m.undo()
        #expect(m.document.masks == [mask])
        #expect(m.session.undoCount == history)
        m.pointerUp(at: Point(x: 60, y: 20))
        #expect(m.document.masks == [mask])
        #expect(try await secretCovered(fixture, at: 10) == 0)

        m.undo()
        #expect(m.document.masks.isEmpty)
        let undone = m.document
        m.pointerDown(at: Point(x: 200, y: 200))
        m.pointerDragged(to: Point(x: 220, y: 220))
        #expect(m.document != undone, "the drag moved the image")
        m.redo()
        #expect(m.document == undone, "Redo during a gesture restores the pre-drag document")
        #expect(m.canRedo, "and keeps the redo entry")
        m.pointerUp(at: Point(x: 220, y: 220))
        #expect(m.document == undone, "mouse-up after the cancelled drag is inert")
        m.redo()
        #expect(m.document.masks == [mask], "the kept redo entry restores the box")
    }
}
