import CoreGraphics
import CryptoKit
import Domain
import Foundation
import Imaging
import MacPlatform
import RecortiaFixtures
import Testing

@testable import Features

@Suite("Historical bug property tests (Features)")
@MainActor
struct HistoricalBugFeaturesPropertyTests {
    @MainActor
    private final class MutableSealIntegrity: PreferenceIntegrityService {
        private let key = SymmetricKey(data: Data(repeating: 11, count: 32))
        var hasActiveSeal = false
        var available = true

        func seal(_ data: Data) -> Data? {
            guard available else { return nil }
            hasActiveSeal = true
            return Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
        }

        func verify(_ data: Data, seal: Data) -> Bool {
            available && HMAC<SHA256>.isValidAuthenticationCode(seal, authenticating: data, using: key)
        }
    }

    @MainActor
    private final class SuspendingPinAssets: ImageAssetService {
        let pending = Pending<Void>()
        private(set) var registered: [AssetID] = []
        private(set) var released: [AssetID] = []

        func importImage(_ data: Data, origin: AssetOrigin) async throws(ImportError) -> ImageAssetInfo {
            throw .corrupt
        }
        func registerCapture(_ image: CGImage, geometry: CaptureGeometry) async throws(ImportError) -> ImageAssetInfo {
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
            let id = AssetID()
            registered.append(id)
            return ImageAssetInfo(
                id: id, pixelSize: PixelSize(width: image.width, height: image.height), origin: .pasted)
        }
        func release(_ id: AssetID) { released.append(id) }
    }

    @Test(
        "SettingsStore (SEC-01/14/29/35): randomized tampering/corruption sequences always fail closed on masking and consent"
    )
    func settingsStoreFailClosedStateSequenceFuzzer() throws {
        var rng = SeededGenerator(seed: 0x5E77_0001)
        for trial in 0..<40 {
            let storage = MemoryPreferenceStorage()
            let integrity = MutableSealIntegrity()
            var store = SettingsStore(storage: storage, integrity: integrity)
            var expectUnverified = false

            for step in 0..<20 {
                let op = Int.random(in: 0...8, using: &rng)
                switch op {
                case 0:
                    // Valid consenting update when currently verified (or clearing when unverified).
                    let wasUnverified = expectUnverified
                    let isUnsupported: Bool
                    if case .unsupportedSchema = store.loadIssue {
                        isUnsupported = true
                    } else {
                        isUnsupported = false
                    }
                    let delay = Int.random(in: 0...10, using: &rng)
                    store.update {
                        $0.autoCopy = true
                        $0.autoSave = true
                        $0.automaticScrollingEnabled = true
                        $0.snapsToInterfaceElements = true
                        $0.writesDiagnosticsFile = true
                        $0.githubUpload = GitHubUploadPreferences(
                            destination: GitHubDestination(owner: "fixture", repository: "private"),
                            automatic: false)
                        $0.captureDelaySeconds = delay
                    }
                    if wasUnverified {
                        #expect(store.autoRedactsSensitiveTextEffective)
                        if !isUnsupported {
                            #expect(storage.values[SettingsStore.sealKey] == nil)
                        }
                    }
                case 1:
                    // Routine unrelated update must NEVER clear unverifiedPrivacyChoice or reseal.
                    let beforeUnsupported: Bool
                    if case .unsupportedSchema = store.loadIssue {
                        beforeUnsupported = true
                    } else {
                        beforeUnsupported = false
                    }
                    let beforeBytes = storage.values[SettingsStore.storageKey]
                    let nextDelay = (store.preferences.captureDelaySeconds + 1) % 11
                    store.update { $0.captureDelaySeconds = nextDelay }
                    if beforeUnsupported {
                        #expect(storage.values[SettingsStore.storageKey] == beforeBytes)
                    }
                    if expectUnverified {
                        #expect(
                            store.autoRedactsSensitiveTextEffective,
                            "trial \(trial) step \(step): routine update dropped fail-closed masking")
                        #expect(
                            storage.values[SettingsStore.sealKey] == nil || beforeUnsupported,
                            "trial \(trial) step \(step): routine update resealed unverified preferences")
                    }
                case 2:
                    // Tamper stored preferences bytes without updating seal.
                    var tampered = store.preferences
                    tampered.autoRedactsSensitiveText = false
                    tampered.autoCopy = true
                    tampered.snapsToInterfaceElements = true
                    let hadSeal = storage.values[SettingsStore.sealKey] != nil || integrity.hasActiveSeal
                    storage.values[SettingsStore.storageKey] = try JSONEncoder().encode(tampered)
                    store = SettingsStore(storage: storage, integrity: integrity)
                    #expect(!store.preferences.grantsSideEffects)
                    #expect(store.loadIssue == .unverifiedConsent)
                    expectUnverified = true
                    #expect(store.autoRedactsSensitiveTextEffective)
                    if hadSeal { #expect(store.autoRedactsSensitiveTextEffective) }
                case 3:
                    // Corrupt JSON bytes while seal or active keychain seal exists.
                    let sealPresent = storage.values[SettingsStore.sealKey] != nil || integrity.hasActiveSeal
                    storage.values[SettingsStore.storageKey] = Data("{corrupt-\(trial)-\(step)".utf8)
                    store = SettingsStore(storage: storage, integrity: integrity)
                    #expect(store.loadIssue == .corrupted)
                    #expect(!store.preferences.grantsSideEffects)
                    expectUnverified = sealPresent
                    if sealPresent { #expect(store.autoRedactsSensitiveTextEffective) }
                case 4:
                    // Future schema version while seal exists.
                    let sealPresent = storage.values[SettingsStore.sealKey] != nil || integrity.hasActiveSeal
                    var future = Preferences()
                    future.schemaVersion = Preferences.currentSchemaVersion + 1
                    future.autoRedactsSensitiveText = false
                    storage.values[SettingsStore.storageKey] = try JSONEncoder().encode(future)
                    store = SettingsStore(storage: storage, integrity: integrity)
                    #expect(store.loadIssue == .unsupportedSchema(Preferences.currentSchemaVersion + 1))
                    #expect(!store.preferences.grantsSideEffects)
                    expectUnverified = sealPresent
                    if sealPresent { #expect(store.autoRedactsSensitiveTextEffective) }
                case 5:
                    // Delete stored preferences blob (SEC-14).
                    let sealPresent = storage.values[SettingsStore.sealKey] != nil || integrity.hasActiveSeal
                    storage.values.removeValue(forKey: SettingsStore.storageKey)
                    store = SettingsStore(storage: storage, integrity: integrity)
                    if sealPresent {
                        #expect(store.loadIssue == .unverifiedConsent)
                        #expect(store.autoRedactsSensitiveTextEffective)
                        expectUnverified = true
                    } else {
                        #expect(store.loadIssue == nil)
                        #expect(!store.autoRedactsSensitiveTextEffective)
                        expectUnverified = false
                    }
                case 6:
                    // Strip stored seal only and reload.
                    let activeSealBefore = integrity.hasActiveSeal
                    storage.values.removeValue(forKey: SettingsStore.sealKey)
                    store = SettingsStore(storage: storage, integrity: integrity)
                    if let issue = store.loadIssue {
                        // Either .unverifiedConsent (valid JSON with side effects or active seal)
                        // or .corrupted / .unsupportedSchema left in storage from an earlier step.
                        if issue == .unverifiedConsent || activeSealBefore {
                            #expect(store.autoRedactsSensitiveTextEffective)
                            expectUnverified = true
                        } else {
                            expectUnverified = false
                        }
                    } else {
                        expectUnverified = false
                    }
                case 7:
                    // Explicit owner review clears unverified privacy state in this session
                    // (while unsupportedSchema still leaves the future-schema blob untouched on disk).
                    let target = (rng.next() & 1) == 1
                    store.setAutoRedactsSensitiveText(target)
                    expectUnverified = false
                    #expect(store.autoRedactsSensitiveTextEffective == target)
                default:
                    // Explicit resetToDefaults always recovers cleanly.
                    store.resetToDefaults()
                    integrity.hasActiveSeal = false
                    storage.values.removeValue(forKey: SettingsStore.sealKey)
                    expectUnverified = false
                    #expect(store.loadIssue == nil)
                    #expect(!store.autoRedactsSensitiveTextEffective)
                    #expect(!store.preferences.grantsSideEffects)
                }
            }
        }
    }

    @Test(
        "EditorModel (MaskingAdmission R-4): random mutations, exports, and OCR/QR are refused while masking is pending"
    )
    func editorMaskingPendingAdmissionFuzzer() async throws {
        var rng = SeededGenerator(seed: 0x0A54_0002)
        for trial in 0..<12 {
            let h = EditorHarness()
            h.sensitiveText.pending = Pending<Void>()
            let model = EditorModel(
                session: EditorFixtures.session(width: 400, height: 300),
                environment: h.model.environment,
                autoRedacts: true)
            await waitFor("detection pending") { h.sensitiveText.pending?.waiterCount == 1 }
            #expect(model.isMaskingPending)

            let initialDoc = model.document
            let initialRev = model.session.revision
            let initialEpoch = model.session.privacyEpoch

            for step in 0..<25 {
                let action = Int.random(in: 0...14, using: &rng)
                let p = Point<DocumentSpace>(
                    x: Double(Int.random(in: 10...350, using: &rng)),
                    y: Double(Int.random(in: 10...250, using: &rng)))
                let rect = Rect<DocumentSpace>(x: p.x, y: p.y, width: 40, height: 30)
                switch action {
                case 0:
                    model.selectTool(.rectangle)
                    model.pointerDown(at: p)
                    model.pointerDragged(to: p.offset(dx: 30, dy: 20))
                    model.pointerUp(at: p.offset(dx: 30, dy: 20))
                case 1: model.setCrop(rect)
                case 2: model.setResizeScale(0.5)
                case 3: model.transformImage(.rotateRight)
                case 4: model.deleteSelection()
                case 5: model.duplicateSelection()
                case 6: model.nudgeSelection(dx: 5, dy: -5)
                case 7: model.undo()
                case 8: model.redo()
                case 9: model.setShowsOutputPreview(true)
                case 10: _ = model.autoTrimCrop()
                case 11: model.measureEdges(at: p)
                case 12: await model.recognizeText()
                case 13: await model.decodeQR()
                default: _ = await model.export(.copy)
                }

                #expect(model.document == initialDoc, "trial \(trial) step \(step): document changed while pending")
                #expect(model.session.revision == initialRev)
                #expect(model.session.privacyEpoch == initialEpoch)
                #expect(model.baseImage == nil)
                #expect(model.outputPreview == nil)
                #expect(h.exporter.snapshotCount == 0)
                #expect(h.clipboard.writes.isEmpty)
                #expect(h.pins.pins.isEmpty)
                #expect(h.recognizer.recognizedSizes.isEmpty)
                #expect(h.qr.decodeCount == 0)
            }

            if trial % 2 == 0 {
                h.sensitiveText.regions = [PixelRect(x: 10, y: 10, width: 40, height: 20)]
                h.sensitiveText.error = nil
            } else {
                h.sensitiveText.regions = []
                h.sensitiveText.error = TestError()
            }
            h.sensitiveText.pending?.resolve(())
            await waitFor("masking settled") { !model.isMaskingPending }
            if trial % 2 == 1 {
                model.dismissNotice()
                #expect(!model.isKeptOnClose, "failed masking must never become reopenable after notice dismissal")
            }
            model.close()
            h.model.close()
        }
    }

    @Test(
        "PinsModel (SEC-28/SEC-30): privacy-epoch invalidation and reopen TOCTOU sequences never leak assets or stale pins"
    )
    func pinsModelEpochInvalidationAndReopenFuzzer() async throws {
        var rng = SeededGenerator(seed: 0x091A_0003)
        for trial in 0..<20 {
            let h = EditorHarness()
            defer { h.model.close() }
            let pins = h.pins
            var session = EditorFixtures.session(width: 120, height: 80)

            // Perform random pin adds, secure mask additions (advancing privacyEpoch), and invalidations.
            for step in 0..<12 {
                let op = Int.random(in: 0...4, using: &rng)
                switch op {
                case 0, 1:
                    let badURL = URL(string: "https://user:pass@evil.example/a")
                    let goodURL = URL(string: "https://github.com/fixture/repo/blob/main/shot.png")
                    let url = (rng.next() & 1) == 0 ? badURL : goodURL
                    _ = try? await pins.pin(session, uploadedURL: url) { session }
                    for pin in pins.pins {
                        if let u = pin.uploadedURL {
                            #expect(ExternalLinkPolicy.canOpen(u))
                        }
                    }
                case 2:
                    _ = try session.addSecureMask(covering: Rect(x: 10, y: 10, width: 20, height: 20))
                    pins.invalidate(documentID: session.document.id, epoch: session.privacyEpoch)
                    for pin in pins.pins where pin.sourceDocumentID == session.document.id {
                        #expect(
                            pin.privacyEpoch >= session.privacyEpoch,
                            "trial \(trial) step \(step): stale pin survived invalidation")
                    }
                case 3:
                    if let first = pins.pins.first { pins.close(first.id) }
                default:
                    pins.closeAll()
                    #expect(pins.pins.isEmpty)
                }
                #expect(pins.pins.count <= PinLimits.maxPins)
                #expect(pins.retainedPixelCount <= PinLimits.maxTotalPixels)
            }

            // Reopen TOCTOU: start reopenSession suspended in registerSanitized, invalidate/close before resuming.
            pins.closeAll()
            let pinID = try await pins.pin(session) { session }
            let assets = SuspendingPinAssets()
            let reopenTask = Task { await pins.reopenSession(for: pinID, assets: assets) }
            await waitFor("registerSanitized waiting") { assets.pending.waiterCount == 1 }
            switch trial % 3 {
            case 0: pins.invalidate(documentID: session.document.id, epoch: session.privacyEpoch + 1)
            case 1: pins.close(pinID)
            default: pins.closeAll()
            }
            assets.pending.resolve(())
            let reopened = await reopenTask.value
            #expect(reopened == nil, "trial \(trial): stale pin reopened across concurrent invalidation")
            #expect(assets.released == assets.registered, "trial \(trial): leaked registered sanitized asset")
        }
    }

    @Test("EditorModel (G-06): Command bypasses CanvasSnapping during drags")
    func editorCommandBypassSnappingProperty() {
        var rng = SeededGenerator(seed: 0x0606_0004)
        for _ in 0..<25 {
            let h = EditorHarness(session: EditorFixtures.session(width: 400, height: 300))
            defer { h.model.close() }
            h.model.selectTool(.rectangle)
            h.drag((20, 20), (80, 80))
            let id = try? #require(h.model.document.annotations.first?.id)
            guard let id else { continue }
            let item = EditorItemID.annotation(id)
            let initialFrame = h.model.frame(of: item)
            h.model.select(item)
            h.model.selectTool(.select)
            // Drag on the left border away from corner/midpoint handles so it moves rather than resizes.
            // Center starts at (50, 50); dragging by delta near (150, 100) puts center within 2 pt of (200, 150).
            let deltaX = 148.5 + Double(Int.random(in: -1...1, using: &rng))
            let deltaY = 98.5 + Double(Int.random(in: -1...1, using: &rng))
            h.drag((20, 35), (20 + deltaX, 35 + deltaY), modifiers: [.command])
            let movedFrame = h.model.frame(of: item)
            if let initialFrame, let movedFrame {
                #expect(abs((movedFrame.minX - initialFrame.minX) - deltaX) < 1e-6)
                #expect(abs((movedFrame.minY - initialFrame.minY) - deltaY) < 1e-6)
            }
            #expect(h.model.snapGuides.isEmpty)

            // Positive control: without Command, the same drag snaps center to (200, 150).
            h.model.undo()
            h.drag((20, 35), (20 + deltaX, 35 + deltaY))
            if let snappedFrame = h.model.frame(of: item) {
                #expect(abs(snappedFrame.midX - 200) < 1e-6)
                #expect(abs(snappedFrame.midY - 150) < 1e-6)
            }
        }
    }

    @Test("CaptureCoordinator freeze: stale read, expiry, display change, and permission loss invariants")
    func captureCoordinatorFreezeFuzzer() async throws {
        var rng = SeededGenerator(seed: 0xF2EE_0005)
        let display = DisplayInfo(
            id: 1, frame: Rect(x: 0, y: 0, width: 100, height: 80), pointPixelScale: 1, fingerprint: "1-100x80@1")
        let otherDisplay = DisplayInfo(
            id: 2, frame: Rect(x: 100, y: 0, width: 100, height: 80), pointPixelScale: 1, fingerprint: "2-100x80@1")
        let img = try #require(makeImage(width: 100, height: 80))
        let geometry = CaptureGeometry(
            source: .display(id: display.id),
            desktopBounds: display.frame,
            pointPixelScale: display.pointPixelScale,
            pixelSize: PixelSize(width: 100, height: 80),
            capturedAt: Date(timeIntervalSince1970: 0))

        for trial in 0..<20 {
            let h = CaptureHarness()
            h.capture.displayList = [display]
            let pending = Pending<Result<(CGImage, CaptureGeometry), CaptureError>>()
            h.capture.pendingCapture = pending
            h.coordinator.start(.region)
            h.coordinator.toggleRegionFreeze(on: display)
            await waitFor("freeze read started") { pending.waiterCount == 1 }

            let mode = Int.random(in: 0...4, using: &rng)
            switch mode {
            case 0:
                // Toggle off before read returns: late read must never publish .frozen.
                h.coordinator.toggleRegionFreeze(on: display)
                #expect(h.coordinator.regionFreeze == nil)
                _ = pending.resolve(.success((img, geometry)))
                await drain()
                #expect(h.coordinator.regionFreeze == nil)
            case 1:
                // Replace request before read returns: late read must not affect new request.
                h.coordinator.start(.region)
                _ = pending.resolve(.success((img, geometry)))
                await drain()
                #expect(h.coordinator.regionFreeze == nil)
            case 2:
                // Resolve valid freeze, then stall clock past 60s without timer running: commit must fail closed.
                _ = pending.resolve(.success((img, geometry)))
                await waitFor("frozen") {
                    if case .frozen = h.coordinator.regionFreeze { return true }
                    return false
                }
                h.clock.stall(bySeconds: 60)
                let committed = h.coordinator.commitRegion(Rect(x: 10, y: 10, width: 20, height: 20), on: display)
                #expect(!committed, "trial \(trial): expired freeze committed")
                #expect(h.coordinator.regionFreeze == nil)
                #expect(h.coordinator.notice == .freezeExpired)
            case 3:
                // Display change drops freeze and fails capture cleanly.
                _ = pending.resolve(.success((img, geometry)))
                await waitFor("frozen") {
                    if case .frozen = h.coordinator.regionFreeze { return true }
                    return false
                }
                h.capture.displayList = [otherDisplay]
                h.coordinator.displayConfigurationChanged()
                #expect(h.coordinator.regionFreeze == nil)
                #expect(h.coordinator.state == .failed(.displayChanged))
            default:
                // Permission loss before expiry/commit fails closed.
                _ = pending.resolve(.success((img, geometry)))
                await waitFor("frozen") {
                    if case .frozen = h.coordinator.regionFreeze { return true }
                    return false
                }
                h.permission.isGranted = false
                h.clock.advance(bySeconds: 1)
                await waitFor("permission denied") { h.coordinator.state == .failed(.permissionDenied) }
                #expect(h.coordinator.regionFreeze == nil)
            }
        }
    }

    @Test("QuickActionsModel: randomized presentation, replacement, OCR, preview, and expiry release all assets")
    func quickActionsLifecycleFuzzer() async {
        var rng = SeededGenerator(seed: 0x2A1C_0006)
        for trial in 0..<15 {
            let h = QuickActionsHarness()
            var heldAssets: Set<AssetID> = []
            var handedToEditor: Set<AssetID> = []
            h.model.onOpenInEditor = { session in
                handedToEditor.formUnion(session.document.assets.keys)
            }

            for step in 0..<10 {
                let op = Int.random(in: 0...6, using: &rng)
                switch op {
                case 0, 1:
                    let session = TestFixtures.session()
                    heldAssets.formUnion(session.document.assets.keys)
                    _ = await h.model.present(session, after: h.export.automaticExportPlan())
                case 2 where h.model.isShown:
                    h.model.setPointerInside(!h.model.isPointerInside)
                case 3 where h.model.isShown:
                    let res = await h.model.copyText()
                    if res.outcome == .copied {
                        #expect(!h.textClipboard.writes.isEmpty)
                    }
                case 4 where h.model.canOpenPreview:
                    try? await h.model.openPreview()
                    if h.model.expandedPreview != nil {
                        _ = h.model.closePreview()
                    }
                case 5 where h.model.isShown:
                    h.model.openInEditor()
                default:
                    h.model.dismiss()
                }
                await drain(5)
                if h.model.capture == nil {
                    let expectedReleased = heldAssets.subtracting(handedToEditor)
                    #expect(
                        Set(h.assets.released) == expectedReleased,
                        "trial \(trial) step \(step): asset release mismatch")
                }
            }
            h.model.dismiss()
            await drain()
            let expectedReleased = heldAssets.subtracting(handedToEditor)
            #expect(Set(h.assets.released) == expectedReleased)
        }
    }

    @Test("EditorGeometry.hits and resize: randomized shapes and handles stay finite with positive dimensions")
    func editorGeometryHitsAndResizeFuzzer() {
        var rng = SeededGenerator(seed: 0xE6E0_0007)
        let rectHandles: [EditorHandle] = [
            .topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left,
        ]
        for _ in 0..<200 {
            let orig = Rect<DocumentSpace>(
                x: Double(Int.random(in: -200...400, using: &rng)),
                y: Double(Int.random(in: -200...400, using: &rng)),
                width: Double(Int.random(in: 10...300, using: &rng)),
                height: Double(Int.random(in: 10...300, using: &rng)))
            let handle = rectHandles[Int.random(in: 0...(rectHandles.count - 1), using: &rng)]
            let target = Point<DocumentSpace>(
                x: Double(Int.random(in: -400...800, using: &rng)),
                y: Double(Int.random(in: -400...800, using: &rng)))
            let keepAspect = (rng.next() & 1) == 1
            let resized = EditorGeometry.resize(orig, handle: handle, to: target, keepAspect: keepAspect, minimum: 4)
            #expect(resized.isValid)
            #expect(resized.width >= 4 - 1e-9 && resized.height >= 4 - 1e-9)

            let rectAnn = Annotation(
                kind: .rectangle(resized),
                style: Annotation.Style(
                    stroke: RGBA(r: 255, g: 0, b: 0),
                    fill: keepAspect ? RGBA(r: 0, g: 0, b: 255) : nil,
                    lineWidth: 2))
            // Center hits iff filled; corner always hits within tolerance.
            let corner = Point<DocumentSpace>(x: resized.minX, y: resized.minY)
            #expect(EditorGeometry.hits(rectAnn, at: corner, tolerance: 2))
            if keepAspect && resized.width >= 20 && resized.height >= 20 {
                #expect(EditorGeometry.hits(rectAnn, at: Point(x: resized.midX, y: resized.midY), tolerance: 1))
            }
        }
    }

    @Test("EditorViewport.clampedBottomInset: matches fitting/setViewportSize across finite and non-finite inputs")
    func editorViewportBottomInsetClampProperty() {
        var rng = SeededGenerator(seed: 0x0524_0008)
        let edgeInsets: [Double] = [-100, -0.5, 0, 12, 52, 400, 10_000, .nan, .infinity, -.infinity]
        for inset in edgeInsets {
            for h in [0.0, 100.0, 720.0] {
                let clamped = EditorViewport.clampedBottomInset(inset, forHeight: h)
                #expect(clamped.isFinite)
                #expect(clamped >= 0)
                if h > 0 { #expect(clamped <= h / 2 + 1e-12) } else { #expect(clamped == 0) }

                let harness = EditorHarness()
                defer { harness.model.close() }
                if h > 0 {
                    harness.model.setViewportSize(Size(width: 980, height: h), backingScale: 2, bottomInset: inset)
                    #expect(harness.model.fitBottomInset == clamped)
                }
            }
        }
        for _ in 0..<150 {
            let h = Double(Int.random(in: 100...1600, using: &rng))
            let inset = Double(Int.random(in: -200...2000, using: &rng))
            let clamped = EditorViewport.clampedBottomInset(inset, forHeight: h)
            #expect(clamped >= 0 && clamped <= h / 2 + 1e-12)
        }
    }
}
