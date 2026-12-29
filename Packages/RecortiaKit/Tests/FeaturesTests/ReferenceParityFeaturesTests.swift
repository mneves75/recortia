import CoreGraphics
import Domain
import Foundation
import Imaging
import Testing

@testable import Features

@Suite("Reference parity features (G-02..G-11)")
@MainActor
struct ReferenceParityFeaturesTests {
    private static func makeCanvas(
        width: Int, height: Int, fill: RGBA, innerRect: (x: Int, y: Int, w: Int, h: Int, color: RGBA)? = nil
    ) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: bitmapInfo))
        ctx.setFillColor(
            red: CGFloat(fill.r) / 255, green: CGFloat(fill.g) / 255, blue: CGFloat(fill.b) / 255,
            alpha: CGFloat(fill.a) / 255)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let inner = innerRect {
            ctx.setFillColor(
                red: CGFloat(inner.color.r) / 255, green: CGFloat(inner.color.g) / 255,
                blue: CGFloat(inner.color.b) / 255, alpha: CGFloat(inner.color.a) / 255)
            // CGContext origin is bottom-left; convert from top-left document coordinates.
            ctx.fill(CGRect(x: inner.x, y: height - inner.y - inner.h, width: inner.w, height: inner.h))
        }
        return try #require(ctx.makeImage())
    }

    @Test("G-02: Erase tool creates a cosmetic erase obfuscation that is undoable")
    func eraseToolCreatesCosmeticObfuscation() {
        let h = EditorHarness()
        defer { h.model.close() }
        h.model.selectTool(.erase)
        #expect(h.model.tool.isCosmeticObfuscation)
        h.drag((20, 20), (100, 80))
        #expect(h.model.document.obfuscations.count == 1)
        #expect(h.model.document.obfuscations.first?.style == .erase)
        if let id = h.model.document.obfuscations.first?.id {
            #expect(h.model.kind(of: .obfuscation(id)) == .erase)
            #expect(h.model.kind(of: .obfuscation(id))?.isCosmetic == true)
        }
        h.model.undo()
        #expect(h.model.document.obfuscations.isEmpty)
    }

    @Test("G-03: autoTrimCrop trims uniform margins in one undo step and posts notice when already tight")
    func autoTrimCropWorkflow() async throws {
        let padded = try Self.makeCanvas(
            width: 200, height: 150, fill: .white, innerRect: (x: 30, y: 20, w: 120, h: 90, color: .black))
        let h = EditorHarness(session: EditorFixtures.session(width: 200, height: 150)) {
            $0.renderer.baseImage = padded
        }
        defer { h.model.close() }
        await waitFor("base image ready") { h.model.baseImage != nil && h.model.isBaseCurrent }

        #expect(h.model.autoTrimCrop())
        #expect(h.model.document.crop == Rect<DocumentSpace>(x: 30, y: 20, width: 120, height: 90))
        h.model.undo()
        #expect(h.model.document.crop == nil)

        // Uniform image -> refuses with .autoTrimNoChange.
        let uniform = try Self.makeCanvas(width: 200, height: 150, fill: .white)
        let h2 = EditorHarness(session: EditorFixtures.session(width: 200, height: 150)) {
            $0.renderer.baseImage = uniform
        }
        defer { h2.model.close() }
        await waitFor("uniform base ready") { h2.model.baseImage != nil && h2.model.isBaseCurrent }
        #expect(!h2.model.autoTrimCrop())
        #expect(h2.model.notice == EditorNotice.autoTrimNoChange)
    }

    @Test("G-04: Clicking with ruler measures contrasting edges and clearRuler clears edgeRuler")
    func edgeRulerClickAndClear() async throws {
        let image = try Self.makeCanvas(
            width: 200, height: 160, fill: .black, innerRect: (x: 40, y: 30, w: 100, h: 80, color: .white))
        let h = EditorHarness(session: EditorFixtures.session(width: 200, height: 160)) {
            $0.renderer.baseImage = image
        }
        defer { h.model.close() }
        await waitFor("base ready") { h.model.baseImage != nil && h.model.isBaseCurrent }

        h.model.selectTool(.ruler)
        h.click(90, 70)
        let edge = try #require(h.model.edgeRuler)
        #expect(edge.horizontalSpan == 100 && edge.verticalSpan == 80)
        h.model.clearRuler()
        #expect(h.model.edgeRuler == nil)
    }

    @Test("G-06: CanvasSnapping aligns dragged item to canvas center, clears on up, and Command bypasses it")
    func canvasSnappingAndCommandBypass() throws {
        let h = EditorHarness(session: EditorFixtures.session(width: 400, height: 300))
        defer { h.model.close() }
        h.model.selectTool(.rectangle)
        h.drag((50, 50), (150, 110))  // 100×60 rect at (50, 50)
        let id = try #require(h.model.document.annotations.first?.id)
        h.model.selectTool(.select)
        h.model.select(.annotation(id))

        // Drag the left stroke (away from its handles) from 50 to 152: origin 152 -> centerline snap 150.
        h.model.pointerDown(at: Point(x: 50, y: 65))
        h.model.pointerDragged(to: Point(x: 152, y: 65))
        #expect(!h.model.snapGuides.isEmpty)
        let snappedFrame = try #require(h.model.frame(of: .annotation(id)))
        #expect(abs(snappedFrame.origin.x - 150) < 0.01)
        h.model.pointerUp(at: Point(x: 152, y: 65))
        #expect(h.model.snapGuides.isEmpty)

        // Holding Command disables snapping. The drag must clear the 3-point click slop.
        h.model.pointerDown(at: Point(x: 150, y: 65), modifiers: [.command])
        h.model.pointerDragged(to: Point(x: 157, y: 65), modifiers: [.command])
        #expect(h.model.snapGuides.isEmpty)
        let unsnappedFrame = try #require(h.model.frame(of: .annotation(id)))
        #expect(abs(unsnappedFrame.origin.x - 157) < 0.01)
        h.model.pointerUp(at: Point(x: 157, y: 65), modifiers: [.command])
    }

    @Test("G-07: Text-snapped highlighter aligns stroke to recognized text lines")
    func highlighterSnapToText() async throws {
        let h = EditorHarness(session: EditorFixtures.session(width: 400, height: 300))
        defer { h.model.close() }
        h.sensitiveText.lines = [PixelRect(x: 60, y: 100, width: 180, height: 22)]
        h.model.selectTool(.highlighter)
        h.model.setSnapsHighlighterToText(true)
        h.drag((50, 100), (250, 122))
        await waitFor("snapped highlight replaced fallback") {
            if case .highlighter(let pts, _) = h.model.document.annotations.first?.kind {
                return pts.count == 2 && pts[0].x == 60 && pts[1].x == 240
            }
            return false
        }
        let annotation = try #require(h.model.document.annotations.first)
        if case .highlighter(let points, _) = annotation.kind {
            #expect(points.count == 2)
            #expect(points[0].x == 60 && points[1].x == 240)
            #expect(points[0].y == 111 && points[1].y == 111)
        } else {
            Issue.record("Expected highlighter annotation")
        }
    }

    @Test("G-08: Framing alignment and inset are undoable edits")
    func framingAlignmentAndInsetEdits() {
        let h = EditorHarness()
        defer { h.model.close() }
        h.model.setFramingAlignment(.topRight)
        #expect(h.model.document.presentation.alignment == .topRight)
        h.model.setFramingInset(Presentation.Inset(width: 20, color: .white))
        #expect(h.model.document.presentation.inset == Presentation.Inset(width: 20, color: .white))
        h.model.undo()
        #expect(h.model.document.presentation.inset == nil)
        h.model.undo()
        #expect(h.model.document.presentation.alignment == .center)
    }

    @Test("G-09: Step style and custom start number apply to new and renumbered steps")
    func stepStyleAndStartNumber() throws {
        let h = EditorHarness()
        defer { h.model.close() }
        h.model.selectTool(.step)
        h.model.setStepStyle(.outlined)
        h.model.setStepStartNumber(5)
        h.click(60, 60)
        h.click(120, 60)
        let steps = h.model.document.annotations
        #expect(steps.count == 2)
        if case .step(_, let n1, let s1) = steps[0].kind, case .step(_, let n2, let s2) = steps[1].kind {
            #expect(n1 == 5 && s1 == .outlined)
            #expect(n2 == 6 && s2 == .outlined)
        } else {
            Issue.record("Expected two step annotations")
        }
        h.model.setStepStartNumber(10)
        h.model.renumberSteps()
        if case .step(_, let n1, _) = h.model.document.annotations[0].kind,
            case .step(_, let n2, _) = h.model.document.annotations[1].kind
        {
            #expect(n1 == 10 && n2 == 11)
        } else {
            Issue.record("Expected renumbered steps")
        }
    }

    @Test("G-10: Pin validates uploadedURL, reopens sanitized session, and reports pinCreated explicitly")
    func pinUploadedURLReopenAndPinCreatedOutcome() async throws {
        let h = EditorHarness()
        defer { h.model.close() }
        let validURL = try #require(URL(string: "https://github.com/org/repo/blob/main/cap.png"))
        let unsafeURL = try #require(URL(string: "javascript:alert(1)"))

        let id1 = try h.pins.add(
            try #require(makeImage(width: 40, height: 30)), source: nil, displayScale: 1, uploadedURL: validURL)
        let id2 = try h.pins.add(
            try #require(makeImage(width: 40, height: 30)), source: nil, displayScale: 1, uploadedURL: unsafeURL)
        #expect(h.pins.pin(for: id1)?.uploadedURL == validURL)
        #expect(h.pins.pin(for: id2)?.uploadedURL == nil)

        // Reopen pin in editor registers sanitized pixels as a new DocumentSession.
        let reopened = try #require(try await h.pins.reopenSession(for: id1, assets: h.assets))
        #expect(reopened.document.canvasSize == Size<DocumentSpace>(width: 40, height: 30))
        #expect(reopened.document.masks.isEmpty)

        // PresentationOutcome.pinCreated is false when closeAll() races with pin render.
        let pinRenderer = EditorFakeRenderer()
        let pinPins = PinsModel(renderer: pinRenderer, settings: h.settings, export: h.export)
        let quick = QuickActionsModel(
            export: h.export, pins: pinPins, renderer: pinRenderer, assets: h.assets, folders: h.folders,
            settings: h.settings, clock: h.clock, textRecognition: h.recognizer, textClipboard: h.textClipboard)
        let pending = Pending<Result<CGImage, TestError>>()
        pinRenderer.pending = pending
        let permission = FakeScreenPermission()
        permission.isGranted = true
        let session = EditorFixtures.session(width: 80, height: 60)
        let task = quick.schedulePresentation(
            session, after: h.export.automaticExportPlan(), pinningIfAllowedBy: permission)
        await waitFor("pin render started") { pending.waiterCount == 1 }
        pinPins.closeAll()
        pinRenderer.pending = nil
        while pending.resolve(.success(try #require(makeImage(width: 80, height: 60)))) {}
        let outcome = await task.value
        #expect(outcome.pinCreated == false)
    }

    @Test("G-11: Retina 2x->1x export downscale halves capture scale only when enabled on Retina captures")
    func retinaDownscaleExport() async throws {
        let h = EditorHarness()
        defer { h.model.close() }
        h.settings.update { $0.downscalesRetinaExports = true }
        let retinaGeo = EditorFixtures.captureGeometry(width: 200, height: 100, scale: 2)
        let retinaSession = EditorFixtures.session(width: 200, height: 100, origin: .captured(retinaGeo))
        let outcome1 = await h.export.export(.copy, session: retinaSession, currentSession: { retinaSession })
        #expect(outcome1 == .copied)
        #expect(h.exporter.lastOptions?.scale == 0.5)

        let standardGeo = EditorFixtures.captureGeometry(width: 200, height: 100, scale: 1)
        let standardSession = EditorFixtures.session(width: 200, height: 100, origin: .captured(standardGeo))
        let outcome2 = await h.export.export(.copy, session: standardSession, currentSession: { standardSession })
        #expect(outcome2 == .copied)
        #expect(h.exporter.lastOptions?.scale == 1.0)

        let imported = EditorFixtures.session(width: 200, height: 100, origin: .imported)
        let outcome3 = await h.export.export(.copy, session: imported, currentSession: { imported })
        #expect(outcome3 == .copied)
        #expect(h.exporter.lastOptions?.scale == 1.0)

        // Explicit 200% scale is preserved rather than silently halved.
        h.settings.update { $0.defaultExportScale = 2.0 }
        let outcome4 = await h.export.export(.copy, session: retinaSession, currentSession: { retinaSession })
        #expect(outcome4 == .copied)
        #expect(h.exporter.lastOptions?.scale == 2.0)
    }

    @Test("Security: unverified preferences fail closed on masking and refuse resealing on unrelated edits")
    func unverifiedPreferencesFailClosedOnMasking() throws {
        let storage = MemoryPreferenceStorage()
        let integrity = FixedKeyPreferenceIntegrity()
        let initial = SettingsStore(storage: storage, integrity: integrity)
        initial.update { $0.autoRedactsSensitiveText = true }

        // Same-user attacker rewrites preferences to disable automatic redaction without valid seal.
        var tampered = initial.preferences
        tampered.autoRedactsSensitiveText = false
        storage.values[SettingsStore.storageKey] = try JSONEncoder().encode(tampered)
        let loaded = SettingsStore(storage: storage, integrity: integrity)
        #expect(loaded.loadIssue == .unverifiedConsent)
        #expect(loaded.autoRedactsSensitiveTextEffective == true)
        #expect(
            CaptureFollowUp.decide(
                purpose: .edit, preferences: loaded.preferences,
                forcesMasking: loaded.autoRedactsSensitiveTextEffective) == .editor(masksSensitiveText: true))

        // A routine update — even attempting to toggle autoRedactsSensitiveText — must NOT clear
        // the unverified override or seal the tampered blob.
        loaded.update { $0.captureDelaySeconds = 5 }
        #expect(storage.values[SettingsStore.sealKey] == nil)
        #expect(loaded.autoRedactsSensitiveTextEffective == true)
        loaded.update { $0.autoRedactsSensitiveText = false }
        #expect(storage.values[SettingsStore.sealKey] == nil)
        #expect(loaded.autoRedactsSensitiveTextEffective == true)

        // Explicit owner review clears the unverified privacy state and seals cleanly.
        loaded.setAutoRedactsSensitiveText(true)
        #expect(storage.values[SettingsStore.sealKey] != nil)
    }

    @Test(
        "Security: corrupted or future-schema preferences with an existing seal still force masking and refuse resealing"
    )
    func invalidSealedPreferencesFailClosedOnMasking() throws {
        // Corrupted blob while a seal is present.
        let corruptStorage = MemoryPreferenceStorage()
        let integrity = FixedKeyPreferenceIntegrity()
        let initial = SettingsStore(storage: corruptStorage, integrity: integrity)
        initial.update { $0.autoRedactsSensitiveText = true }
        #expect(corruptStorage.values[SettingsStore.sealKey] != nil)

        corruptStorage.values[SettingsStore.storageKey] = Data("{not valid json".utf8)
        let corruptLoaded = SettingsStore(storage: corruptStorage, integrity: integrity)
        #expect(corruptLoaded.loadIssue == .corrupted)
        #expect(corruptLoaded.autoRedactsSensitiveTextEffective == true)
        corruptLoaded.update { $0.captureDelaySeconds = 4 }
        #expect(corruptStorage.values[SettingsStore.sealKey] == nil)
        #expect(corruptLoaded.autoRedactsSensitiveTextEffective == true)
        // Reloading after an unrelated edit must still preserve forced masking even without an active seal.
        let corruptReloaded = SettingsStore(storage: corruptStorage, integrity: integrity)
        #expect(corruptReloaded.autoRedactsSensitiveTextEffective == true)
        // Explicit owner review clears the override and seals the chosen value.
        corruptReloaded.setAutoRedactsSensitiveText(false)
        #expect(corruptReloaded.autoRedactsSensitiveTextEffective == false)
        #expect(corruptStorage.values[SettingsStore.sealKey] != nil)

        // Newer schema blob while a seal is present.
        let futureStorage = MemoryPreferenceStorage()
        let initialFuture = SettingsStore(storage: futureStorage, integrity: integrity)
        initialFuture.update { $0.autoRedactsSensitiveText = true }
        var future = Preferences()
        future.schemaVersion = Preferences.currentSchemaVersion + 1
        let futureBytes = try JSONEncoder().encode(future)
        futureStorage.values[SettingsStore.storageKey] = futureBytes
        let futureLoaded = SettingsStore(storage: futureStorage, integrity: integrity)
        #expect(futureLoaded.loadIssue == .unsupportedSchema(Preferences.currentSchemaVersion + 1))
        #expect(futureLoaded.autoRedactsSensitiveTextEffective == true)
        futureLoaded.update { $0.captureDelaySeconds = 4 }
        #expect(futureStorage.values[SettingsStore.storageKey] == futureBytes)
        #expect(futureLoaded.autoRedactsSensitiveTextEffective == true)
    }

    @Test("Security: PinsModel.reopenSession refuses stale pin after privacy invalidation and releases asset")
    func pinReopenRefusesInvalidatedPin() async throws {
        @MainActor
        final class SuspendingAssets: ImageAssetService {
            let pending = Pending<Void>()
            private(set) var released: [AssetID] = []
            func importImage(_ data: Data, origin: AssetOrigin) async throws(ImportError) -> ImageAssetInfo {
                throw .corrupt
            }
            func registerCapture(_ image: CGImage, geometry: CaptureGeometry) async throws(ImportError)
                -> ImageAssetInfo
            {
                throw .corrupt
            }
            func registerCapture(_ image: DecodedImage, geometry: CaptureGeometry) async -> ImageAssetInfo {
                ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 1, height: 1), origin: .imported)
            }
            func registerStitched(_ image: CGImage, partialReason: ScrollPartialReason?, pointPixelScale: Double)
                async throws(ImportError) -> ImageAssetInfo
            {
                throw .corrupt
            }
            func registerSanitized(_ image: CGImage) async throws(ImportError) -> ImageAssetInfo {
                await pending.wait()
                return ImageAssetInfo(
                    id: AssetID(), pixelSize: PixelSize(width: image.width, height: image.height), origin: .pasted)
            }
            func release(_ id: AssetID) { released.append(id) }
        }

        let h = EditorHarness()
        defer { h.model.close() }
        let docID = DocumentID()
        let identity = RequestIdentity(documentID: docID, revision: 1, privacyEpoch: 1)
        let pinID = try h.pins.add(
            try #require(makeImage(width: 32, height: 24)), source: identity, displayScale: 1)
        let assets = SuspendingAssets()
        let task = Task { try await h.pins.reopenSession(for: pinID, assets: assets) }
        await waitFor("reopen suspended") { assets.pending.waiterCount == 1 }
        // Newer secure mask invalidates the pin while registration is suspended.
        h.pins.invalidate(documentID: docID, epoch: 2)
        assets.pending.resolve(())
        let reopened = try await task.value
        #expect(reopened == nil)
        #expect(assets.released.count == 1)
    }
}
