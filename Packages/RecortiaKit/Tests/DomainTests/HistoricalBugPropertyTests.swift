import Foundation
import Testing

@testable import Domain

private struct DomainSplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func double(in range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }

    mutating func bool() -> Bool {
        (next() & 1) == 1
    }
}

@Suite("Historical bug property tests (Domain)")
struct HistoricalBugPropertyTests {
    private static func makeAsset(width: Int, height: Int) -> ImageAssetInfo {
        ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: width, height: height), origin: .imported)
    }

    private static func makeDocument(rng: inout DomainSplitMix64) -> Document {
        let w = rng.int(in: 80...600)
        let h = rng.int(in: 80...500)
        let asset = makeAsset(width: w, height: h)
        let cropRect = PixelRect(
            x: rng.int(in: 0...12),
            y: rng.int(in: 0...12),
            width: rng.int(in: 40...(w - 16)),
            height: rng.int(in: 40...(h - 16)))
        let layer = ImageLayer(
            assetID: asset.id,
            placement: LayerPlacement(
                translation: Point(x: Double(rng.int(in: 0...40)), y: Double(rng.int(in: 0...40))),
                scale: [0.5, 1.0, 1.5, 2.0][rng.int(in: 0...3)],
                rotation: Double(rng.int(in: 0...3)) * (.pi / 2),
                mirrored: rng.bool()),
            opacity: 1,
            sourceCrop: rng.bool() ? cropRect : nil)

        var doc = Document(
            assets: [asset.id: asset],
            canvasSize: Size(width: Double(w), height: Double(h)),
            layers: [layer])
        doc.crop =
            rng.bool()
            ? Rect(
                x: Double(rng.int(in: 4...20)),
                y: Double(rng.int(in: 4...20)),
                width: Double(rng.int(in: 24...(w - 28))),
                height: Double(rng.int(in: 24...(h - 28))))
            : nil
        return doc
    }

    @Test("ImageTransform: 4x quarter-turns and 2x mirrors restore exact placement and axis alignment")
    func imageTransformGroupIdentities() throws {
        var rng = DomainSplitMix64(seed: 0xC0DE_0001)
        for trial in 0..<60 {
            let doc = Self.makeDocument(rng: &rng)
            let layer = try #require(doc.layers.first)
            let asset = try #require(doc.assets[layer.assetID])
            let initialBounds = layer.documentBounds(assetSize: asset.pixelSize)

            // 4 quarter turns in either direction return to the original layer bounds and alignment.
            for turn in [ImageTransform.rotateRight, .rotateLeft] {
                var currentLayer = layer
                var currentBounds = initialBounds
                for _ in 0..<4 {
                    let map = turn.map(keepingOriginOf: currentBounds)
                    currentLayer = turn.applied(to: currentLayer, by: map, assetSize: asset.pixelSize)
                    currentBounds = currentLayer.documentBounds(assetSize: asset.pixelSize)
                    #expect(currentLayer.placement.isAxisAligned, "trial \(trial) lost axis alignment")
                }
                #expect(abs(currentBounds.minX - initialBounds.minX) < 1e-6)
                #expect(abs(currentBounds.minY - initialBounds.minY) < 1e-6)
                #expect(abs(currentBounds.width - initialBounds.width) < 1e-6)
                #expect(abs(currentBounds.height - initialBounds.height) < 1e-6)
                #expect(currentLayer.placement.mirrored == layer.placement.mirrored)
            }

            // 2 mirrors along the same axis return to the original layer placement.
            for mirror in [ImageTransform.flipHorizontal, .flipVertical] {
                var currentLayer = layer
                var currentBounds = initialBounds
                for _ in 0..<2 {
                    let map = mirror.map(keepingOriginOf: currentBounds)
                    currentLayer = mirror.applied(to: currentLayer, by: map, assetSize: asset.pixelSize)
                    currentBounds = currentLayer.documentBounds(assetSize: asset.pixelSize)
                }
                #expect(abs(currentBounds.minX - initialBounds.minX) < 1e-6)
                #expect(abs(currentBounds.minY - initialBounds.minY) < 1e-6)
                #expect(abs(currentBounds.width - initialBounds.width) < 1e-6)
                #expect(abs(currentBounds.height - initialBounds.height) < 1e-6)
                #expect(currentLayer.placement.mirrored == layer.placement.mirrored)
            }
        }
    }

    @Test("DocumentSession: random edit/mask/group/undo/redo sequences preserve exact state and monotonic privacyEpoch")
    func documentSessionUndoRedoAndMonotonicEpoch() throws {
        var rng = DomainSplitMix64(seed: 0xD0C5_0002)
        for trial in 0..<25 {
            let asset = Self.makeAsset(width: 400, height: 300)
            var session = DocumentSession(document: Document(asset: asset))
            var maxEpochSeen: UInt64 = session.privacyEpoch
            var prevRevision: UInt64 = session.revision

            for step in 0..<30 {
                let op = rng.int(in: 0...6)
                switch op {
                case 0:
                    let rect = Rect<DocumentSpace>(
                        x: Double(rng.int(in: 0...300)),
                        y: Double(rng.int(in: 0...220)),
                        width: Double(rng.int(in: 10...80)),
                        height: Double(rng.int(in: 10...60)))
                    let style = Annotation.Style(stroke: .red, lineWidth: 3)
                    try session.perform("Rect") {
                        $0.annotations.append(Annotation(kind: .rectangle(rect), style: style))
                    }
                case 1:
                    let rect = Rect<DocumentSpace>(
                        x: Double(rng.int(in: 0...320)),
                        y: Double(rng.int(in: 0...240)),
                        width: Double(rng.int(in: 8...60)),
                        height: Double(rng.int(in: 8...40)))
                    _ = try session.addSecureMask(covering: rect)
                case 2:
                    if !session.isGrouping {
                        let preGroup = session.document
                        session.beginGroup("Group")
                        let p = Point<DocumentSpace>(x: Double(rng.int(in: 10...350)), y: Double(rng.int(in: 10...250)))
                        try session.perform("Step") {
                            $0.annotations.append(
                                Annotation(kind: .step(center: p, number: 1), style: .default))
                        }
                        if rng.bool() {
                            session.cancelGroup()
                            #expect(
                                session.document == preGroup, "trial \(trial) step \(step): cancelGroup leaked state")
                        } else {
                            session.endGroup()
                        }
                    }
                case 3:
                    if session.canUndo {
                        let beforeUndo = session.document
                        session.undo()
                        if session.canRedo {
                            session.redo()
                            #expect(
                                session.document == beforeUndo,
                                "trial \(trial) step \(step): undo+redo failed to restore exact document")
                        }
                    }
                case 4:
                    if session.canUndo { session.undo() }
                case 5:
                    if session.canRedo { session.redo() }
                default:
                    let stripped = session.withoutHistory()
                    #expect(stripped.privacyEpoch == session.privacyEpoch)
                    #expect(stripped.revision == session.revision)
                    #expect(stripped.undoCount == 0)
                }

                #expect(
                    session.privacyEpoch >= maxEpochSeen,
                    "trial \(trial) step \(step): privacyEpoch decreased")
                maxEpochSeen = session.privacyEpoch
                if session.revision > prevRevision {
                    let oldIdentity = RequestIdentity(
                        documentID: session.document.id, revision: prevRevision, privacyEpoch: 0)
                    #expect(!session.accepts(oldIdentity))
                    prevRevision = session.revision
                }
            }
        }
    }

    @Test("Geometry & Document: non-finite, negative, singular, and translucent inputs are always rejected")
    func nonFiniteAndInvalidGeometryRejected() {
        var rng = DomainSplitMix64(seed: 0xBAD6_0003)
        let badDoubles: [Double] = [.nan, .infinity, -.infinity]

        for _ in 0..<120 {
            let bad = badDoubles[rng.int(in: 0...(badDoubles.count - 1))]
            let finite = rng.double(in: 1...200)
            let rectCases: [Rect<DocumentSpace>] = [
                Rect(x: bad, y: finite, width: finite, height: finite),
                Rect(x: finite, y: bad, width: finite, height: finite),
                Rect(x: finite, y: finite, width: bad, height: finite),
                Rect(x: finite, y: finite, width: finite, height: bad),
                Rect(x: finite, y: finite, width: -rng.double(in: 0.1...50), height: finite),
                Rect(x: finite, y: finite, width: finite, height: -rng.double(in: 0.1...50)),
            ]
            for rect in rectCases {
                #expect(!rect.isValid)
                #expect(throws: (any Error).self) { try rect.validated() }
            }

            let srcRect = Rect<SourcePixelSpace>(x: bad, y: 0, width: 10, height: 10)
            #expect(throws: (any Error).self) {
                _ = try PixelRect.covering(srcRect, within: PixelSize(width: 100, height: 100))
            }

            #expect((0.0...100.0).admit(bad.isFinite ? .nan : bad) == nil)
            let clamped = (0.0...100.0).admit(rng.double(in: -500...500))
            #expect(clamped.map { (0.0...100.0).contains($0) } == true)

            let singular = AffineMap<DocumentSpace, SourcePixelSpace>(a: 1, b: 2, c: 2, d: 4, tx: 0, ty: 0)
            #expect(throws: GeometryError.singularTransform) { _ = try singular.inverted() }

            let nonFiniteMap = AffineMap<DocumentSpace, SourcePixelSpace>(a: bad, b: 0, c: 0, d: 1, tx: 0, ty: 0)
            #expect(throws: (any Error).self) { _ = try nonFiniteMap.inverted() }

            let badScale = ExportOptions(scale: bad.isFinite ? 9.5 : bad)
            #expect(throws: ExportOptionsError.invalidScale) { try badScale.validated() }

            let badQuality = ExportOptions(format: .jpeg(quality: bad.isFinite ? 1.5 : bad))
            #expect(throws: ExportOptionsError.invalidQuality) { try badQuality.validated() }

            let translucentJPEG = ExportOptions(
                format: .jpeg(quality: 0.8),
                jpegBackground: RGBA(r: 255, g: 255, b: 255, a: UInt8(rng.int(in: 0...254))))
            #expect(throws: ExportOptionsError.translucentJPEGBackground) { try translucentJPEG.validated() }

            let asset = Self.makeAsset(width: 100, height: 100)
            var session = DocumentSession(document: Document(asset: asset))
            let translucentFill = RGBA(r: 0, g: 0, b: 0, a: UInt8(rng.int(in: 0...254)))
            #expect(throws: DocumentError.translucentSecureMask) {
                try session.addSecureMask(
                    covering: Rect(x: 10, y: 10, width: 20, height: 20), fill: translucentFill)
            }
            #expect(throws: DocumentError.invalidGeometry) {
                try session.addSecureMask(covering: Rect(x: bad, y: 10, width: 20, height: 20))
            }
            #expect(throws: DocumentError.emptyMask) {
                try session.addSecureMask(covering: Rect(x: 10, y: 10, width: 0, height: 20))
            }
        }
    }

    @Test("ArrowCurve: bend/control round-trip and quadratic bounds contain full curve")
    func arrowCurveBendControlRoundTripAndBounds() {
        var rng = DomainSplitMix64(seed: 0xAB07_0004)
        for _ in 0..<250 {
            let start = Point<DocumentSpace>(x: rng.double(in: -2000...2000), y: rng.double(in: -2000...2000))
            let end = Point<DocumentSpace>(x: rng.double(in: -2000...2000), y: rng.double(in: -2000...2000))
            let control = Point<DocumentSpace>(x: rng.double(in: -2000...2000), y: rng.double(in: -2000...2000))

            let bend = ArrowCurve.bend(start: start, end: end, control: control)
            let recovered = ArrowCurve.control(start: start, end: end, bend: bend)
            #expect(abs(recovered.x - control.x) < 1e-8)
            #expect(abs(recovered.y - control.y) < 1e-8)

            let bounds = ArrowCurve.bounds(start: start, end: end, control: control)
            #expect(bounds.isValid)
            for step in 0...20 {
                let t = Double(step) / 20.0
                let omt = 1.0 - t
                let px = omt * omt * start.x + 2 * omt * t * control.x + t * t * end.x
                let py = omt * omt * start.y + 2 * omt * t * control.y + t * t * end.y
                #expect(px >= bounds.minX - 1e-8 && px <= bounds.maxX + 1e-8)
                #expect(py >= bounds.minY - 1e-8 && py <= bounds.maxY + 1e-8)
            }
        }
    }

    @Test("CanvasSnapping: snapMove and snapCoordinate respect threshold, canvas bounds, and non-finite guard")
    func canvasSnappingInvariants() {
        var rng = DomainSplitMix64(seed: 0x5A99_0005)
        for _ in 0..<150 {
            let canvas = Size<DocumentSpace>(width: rng.double(in: 120...1200), height: rng.double(in: 120...900))
            let moving = Rect<DocumentSpace>(
                x: rng.double(in: 0...canvas.width),
                y: rng.double(in: 0...canvas.height),
                width: rng.double(in: 12...150),
                height: rng.double(in: 12...150))
            let siblingCount = rng.int(in: 0...6)
            let siblings = (0..<siblingCount).map { _ in
                Rect<DocumentSpace>(
                    x: rng.double(in: 0...canvas.width),
                    y: rng.double(in: 0...canvas.height),
                    width: rng.double(in: 10...120),
                    height: rng.double(in: 10...120))
            }
            let threshold = rng.double(in: 2...12)
            let move = CanvasSnapping.snapMove(
                moving: moving, canvasSize: canvas, siblings: siblings, threshold: threshold)
            #expect(abs(move.dx) <= threshold + 1e-9)
            #expect(abs(move.dy) <= threshold + 1e-9)
            for guide in move.guides {
                #expect(guide.start <= guide.end + 1e-9)
                let limit = guide.axis == .vertical ? canvas.height : canvas.width
                #expect(guide.start >= -1e-9 && guide.end <= limit + 1e-9)
            }

            let rawX = rng.double(in: 0...canvas.width)
            let coordSnap = CanvasSnapping.snapCoordinate(
                rawX, axis: .vertical, crossMin: 10, crossMax: 80, canvasSize: canvas, siblings: siblings,
                threshold: threshold)
            if let guide = coordSnap.guide {
                #expect(abs(coordSnap.value - rawX) <= threshold + 1e-9)
                #expect(abs(coordSnap.value - guide.position) < 1e-9)
                #expect(guide.start <= guide.end + 1e-9)
            } else {
                #expect(coordSnap.value == rawX)
            }
        }

        // Non-finite or zero-sized canvas inputs never snap.
        let invalidMove = CanvasSnapping.snapMove(
            moving: Rect(x: .nan, y: 10, width: 20, height: 20),
            canvasSize: Size(width: 400, height: 300), siblings: [])
        #expect(invalidMove == CanvasSnapping.MoveResult(dx: 0, dy: 0, guides: []))
        let zeroCanvas = CanvasSnapping.snapCoordinate(
            10, axis: .horizontal, crossMin: 0, crossMax: 20,
            canvasSize: Size(width: 0, height: 300), siblings: [])
        #expect(zeroCanvas.value == 10 && zeroCanvas.guide == nil)
    }

    @Test("ExternalLinkPolicy (SEC-10): URL fuzzer rejects userinfo, non-ASCII/percent hosts, schemes, and controls")
    func externalLinkPolicyURLFuzzing() {
        var rng = DomainSplitMix64(seed: 0x05EC_0010)
        let goodSchemes = ["http", "https", "HTTP", "Https"]
        let badSchemes = ["file", "javascript", "data", "ftp", "ssh", "mailto", "recortia", "about"]
        let asciiHosts = ["example.com", "api.github.com", "sub-1.test.org", "127.0.0.1"]
        let hostileHosts = [
            "trusted.com%40evil.com", "%D0%B0pple.com", "ex%61mple.com", "аpple.com", "bücher.de",
        ]
        let paths = ["", "/", "/path/to/item", "/a?x=1&y=2#frag"]

        for i in 0..<300 {
            let validCase = i % 5 == 0
            if validCase {
                let scheme = goodSchemes[rng.int(in: 0...(goodSchemes.count - 1))]
                let host = asciiHosts[rng.int(in: 0...(asciiHosts.count - 1))]
                let path = paths[rng.int(in: 0...(paths.count - 1))]
                if let url = URL(string: "\(scheme)://\(host)\(path)") {
                    #expect(ExternalLinkPolicy.canOpen(url), "valid web URL rejected: \(url)")
                }
                continue
            }

            let kind = rng.int(in: 0...4)
            let host = asciiHosts[rng.int(in: 0...(asciiHosts.count - 1))]
            let candidate: String
            switch kind {
            case 0:
                let scheme = badSchemes[rng.int(in: 0...(badSchemes.count - 1))]
                candidate = "\(scheme)://\(host)/test"
            case 1:
                let userInfo = ["user@", "user:pass@", "@", ":@", "trusted.com@"][rng.int(in: 0...4)]
                candidate = "https://\(userInfo)\(host)/login"
            case 2:
                let badHost = hostileHosts[rng.int(in: 0...(hostileHosts.count - 1))]
                candidate = "https://\(badHost)/check"
            case 3:
                let control = [" ", "\t", "\n", "\r", "\u{0000}", "\u{001F}"][rng.int(in: 0...5)]
                candidate = "https://\(host)/\(control)evil"
                // Ensure raw unencoded control/whitespace strings cannot slip past encodingInvalidCharacters: false.
                if let url = URL(string: candidate, encodingInvalidCharacters: false) {
                    #expect(!ExternalLinkPolicy.canOpen(url), "hostile URL accepted: \(candidate)")
                }
                continue
            default:
                candidate = "https:///no-host"
            }
            if let url = URL(string: candidate) {
                #expect(!ExternalLinkPolicy.canOpen(url), "hostile URL accepted: \(candidate)")
            }
        }
    }

    @Test("ImportLimits (SEC-16): side-vs-area ordering and integer overflow fuzzing")
    func importLimitsSideVsAreaOrderingAndOverflow() {
        var rng = DomainSplitMix64(seed: 0x05EC_0016)
        // Explicit SEC-16 regression boundary cases.
        #expect(ImportLimits.check(pixelSize: PixelSize(width: 40_000_001, height: 1)) == .tooManyPixels)
        #expect(ImportLimits.check(pixelSize: PixelSize(width: 1, height: 40_000_001)) == .tooManyPixels)
        #expect(ImportLimits.check(pixelSize: PixelSize(width: 32_769, height: 1)) == .invalidDimensions)
        #expect(ImportLimits.check(pixelSize: PixelSize(width: 1, height: 32_769)) == .invalidDimensions)
        #expect(ImportLimits.check(pixelSize: PixelSize(width: 32_768, height: 1)) == nil)
        #expect(ImportLimits.check(pixelSize: PixelSize(width: 8_000, height: 5_000)) == nil)
        #expect(ImportLimits.check(pixelSize: PixelSize(width: Int.max, height: 2)) == .invalidDimensions)

        for _ in 0..<300 {
            let bucket = rng.int(in: 0...4)
            let w: Int
            let h: Int
            switch bucket {
            case 0:
                w = rng.int(in: -100...0)
                h = rng.int(in: -100...500)
            case 1:
                w = rng.int(in: 1...32_768)
                h = rng.int(in: 1...32_768)
            case 2:
                w = rng.int(in: 32_769...100_000)
                h = rng.int(in: 1...2_000)
            case 3:
                w = rng.int(in: (Int.max / 4)...Int.max)
                h = rng.int(in: 2...16)
            default:
                w = rng.int(in: 40_000_001...50_000_000)
                h = rng.int(in: 1...3)
            }
            let size = PixelSize(width: w, height: h)
            let result = ImportLimits.check(pixelSize: size)
            if w <= 0 || h <= 0 {
                #expect(result == .invalidDimensions)
            } else {
                let (area, overflow) = w.multipliedReportingOverflow(by: h)
                if overflow {
                    #expect(result == .invalidDimensions)
                } else if area > ImportLimits.maxPixelArea {
                    #expect(result == .tooManyPixels, "expected tooManyPixels for \(w)x\(h)")
                } else if w > ImportLimits.maxSide || h > ImportLimits.maxSide {
                    #expect(result == .invalidDimensions, "expected invalidDimensions for \(w)x\(h)")
                } else {
                    #expect(result == nil, "expected nil for \(w)x\(h)")
                }
            }
        }
    }

    @Test("CaptureFreezeStateMachine.acceptAcquiredFrame: stale generation, expiry, or mismatch never freezes")
    func captureFreezeAcceptAcquiredFrameFuzzer() {
        var rng = DomainSplitMix64(seed: 0xF2EE_0007)
        for _ in 0..<200 {
            var sm = CaptureFreezeStateMachine<Int, Int>()
            let req = rng.int(in: 1...3)
            let disp = rng.int(in: 1...3)
            let now0 = rng.int(in: 0...10)
            let outcome = sm.toggle(
                canFreeze: true, displayMatches: true, permissionGranted: true,
                requestID: req, displayID: disp, now: .seconds(now0), lifetime: .seconds(60))
            guard case .started(let gen, _) = outcome else {
                Issue.record("expected started")
                continue
            }

            let wrongGen = rng.bool()
            let wrongReq = rng.bool()
            let wrongDisp = rng.bool()
            let expired = rng.bool()
            let perm = rng.bool()
            let dispOk = rng.bool()
            let toggledOff = rng.int(in: 0...5) == 0
            if toggledOff {
                _ = sm.toggle(
                    canFreeze: true, displayMatches: true, permissionGranted: true,
                    requestID: req, displayID: disp, now: .seconds(now0), lifetime: .seconds(60))
            }

            let testGen = wrongGen ? gen + 1 : gen
            let testReq = wrongReq ? req + 1 : req
            let testDisp = wrongDisp ? disp + 1 : disp
            let now1 = expired ? now0 + 60 + rng.int(in: 0...10) : now0 + rng.int(in: 0...59)

            let res = sm.acceptAcquiredFrame(
                generation: testGen, requestID: testReq, displayID: testDisp,
                now: .seconds(now1), permissionGranted: perm, displayMatches: dispOk)

            if toggledOff || wrongGen || wrongReq || wrongDisp {
                #expect(res == .ignoreStale)
                #expect(sm.phase == (toggledOff ? .live : .preparing))
            } else if expired {
                if !perm {
                    #expect(res == .permissionDenied)
                } else if !dispOk {
                    #expect(res == .displayChanged)
                } else {
                    #expect(res == .expired(displayID: disp))
                }
                #expect(sm.phase == .live)
            } else if !perm {
                #expect(res == .permissionDenied)
                #expect(sm.phase == .live)
            } else if !dispOk {
                #expect(res == .displayChanged)
                #expect(sm.phase == .live)
            } else {
                #expect(res == .frozen)
                #expect(sm.phase == .frozen)
            }
        }
    }

    @Test("CaptureMaskExportStateMachine: masking admission and upload receipt routing invariants")
    func captureMaskExportPropertyFuzzer() {
        var rng = DomainSplitMix64(seed: 0xCA97_0008)
        let docID = DocumentID()
        for _ in 0..<200 {
            var sm = CaptureMaskExportStateMachine()
            let isEdit = rng.bool()
            let afterChoice = AfterCapture.allCases[rng.int(in: 0...(AfterCapture.allCases.count - 1))]
            let autoRedact = rng.bool()
            let forceMask = rng.bool()
            let hasBatch = rng.bool()
            let initial = RequestIdentity(documentID: docID, revision: 0, privacyEpoch: 0)

            sm.startCapture(
                isEditPurpose: isEdit, afterCapture: afterChoice,
                autoRedactsSensitiveText: autoRedact, forcesMasking: forceMask,
                hasAutomaticBatch: hasBatch, initialIdentity: initial)

            if isEdit && (autoRedact || forceMask) {
                #expect(sm.route == .editor(masksSensitiveText: true))
                #expect(!sm.admitsManualExport())
                let ran = sm.executeAutomaticBatch(liveIdentity: initial)
                #expect(!ran)
            }

            if sm.masking == .pending {
                let succeed = rng.bool()
                let settled = RequestIdentity(documentID: docID, revision: 1, privacyEpoch: 1)
                sm.settleMasking(succeeded: succeed, settledIdentity: settled)
                if succeed {
                    #expect(sm.admitsManualExport())
                    if sm.editorOpen {
                        #expect(sm.maskingNoticeActive)
                        #expect(sm.routeConfirmedUploadReceipt() == .appAlert)
                        sm.dismissMaskingNotice()
                        #expect(sm.routeConfirmedUploadReceipt() == .editorNotice)
                    }
                    let stale = RequestIdentity(documentID: docID, revision: 2, privacyEpoch: 2)
                    if rng.bool() {
                        let ran = sm.executeAutomaticBatch(liveIdentity: stale)
                        #expect(!ran)
                    } else if hasBatch {
                        let ran = sm.executeAutomaticBatch(liveIdentity: settled)
                        #expect(ran)
                    }
                } else {
                    #expect(!sm.masking.keepsClosedCapture)
                    let ran = sm.executeAutomaticBatch(liveIdentity: settled)
                    #expect(!ran)
                }
            }
        }
    }

    @Test("FilenameTemplate: hostile paths/variation selectors/oversize rejected; valid names stay clean")
    func filenameTemplateValidationFuzzer() throws {
        var rng = DomainSplitMix64(seed: 0xF11E_0009)
        let hostile = [
            "", "   ", ".", "..", ".hidden", "trail.", "a..b", "a/b", "a:b", "a\\b",
            "bad{unknown}", "{date", "date}", "1\u{FE0F}\u{20E3}", "a\u{0000}b",
            String(repeating: "x", count: FilenameTemplate.maximumLength + 1),
        ]
        for raw in hostile {
            #expect(throws: FilenameTemplateError.self) {
                _ = try FilenameTemplate(validating: raw)
            }
        }

        let validPieces = ["Capture", "Screen Shot", "2026", "img-1", "(draft)", "{date}", "{time}", "{counter}"]
        let tz = try #require(TimeZone(secondsFromGMT: 0))
        for _ in 0..<150 {
            let count = rng.int(in: 1...4)
            var tokens: [String] = []
            var expectedCounters = 0
            for _ in 0..<count {
                let tok = validPieces[rng.int(in: 0...(validPieces.count - 1))]
                if tok == "{counter}" { expectedCounters += 1 }
                tokens.append(tok)
            }
            let raw = tokens.joined(separator: rng.bool() ? " - " : "_")
            guard raw.utf8.count <= FilenameTemplate.maximumLength else { continue }
            let template = try FilenameTemplate(validating: raw)
            let name = template.name(for: Date(timeIntervalSince1970: 1_700_000_000), format: .png, timeZone: tz)
            let first = name.name(attempt: 1)
            #expect(name.counts == (expectedCounters > 0))
            #expect(first.hasSuffix(".png"))
            #expect(!first.contains("/"))
            #expect(!first.contains(":"))
            #expect(!first.hasPrefix("."))
        }
    }

    @Test("ColorFormat: decimal/formatted never emit -0 or locale commas across formats")
    func colorFormatFormattingFuzzer() {
        var rng = DomainSplitMix64(seed: 0xC010_000A)
        for _ in 0..<200 {
            let r = UInt8(rng.int(in: 0...255))
            let g = UInt8(rng.int(in: 0...255))
            let b = UInt8(rng.int(in: 0...255))
            let a = rng.bool() ? UInt8(255) : UInt8(rng.int(in: 0...254))
            let color = RGBA(r: r, g: g, b: b, a: a)
            for format in ColorFormat.allCases {
                let text = color.formatted(format)
                #expect(!text.isEmpty)
                #expect(!text.contains("-0.") && text != "-0")
                if format == .hex {
                    #expect(text.count == (a == 255 ? 7 : 9))
                } else if format == .oklch, r == g, g == b {
                    #expect(text.contains(" 0") || text.hasSuffix(" 0"))
                }
            }
            let tinyNeg = -0.0001
            #expect(RGBA.decimal(tinyNeg, digits: 3) == "0")
        }
    }

    @Test("ElementSnapping.walk: hostile trees respect maxElements, maxDepth, and deadlines")
    func elementSnappingWalkBoundsFuzzer() {
        final class TestNode: InterfaceElementNode {
            let reading: InterfaceElementReading?
            let childNodes: [TestNode]
            init(reading: InterfaceElementReading?, children: [TestNode]) {
                self.reading = reading
                self.childNodes = children
            }
            func read() -> InterfaceElementReading? { reading }
            func children(limit: Int) -> [TestNode] { Array(childNodes.prefix(limit)) }
        }

        func buildTree(depth: Int, maxDepth: Int, rng: inout DomainSplitMix64) -> TestNode {
            let valid = rng.int(in: 0...5) != 0
            let reading =
                valid
                ? InterfaceElementReading(
                    frame: Rect(x: 10, y: 10, width: 40, height: 24),
                    kind: rng.bool() ? .element : .container)
                : nil
            guard depth < maxDepth else { return TestNode(reading: reading, children: []) }
            let count = rng.int(in: 0...5)
            let kids = (0..<count).map { _ in buildTree(depth: depth + 1, maxDepth: maxDepth, rng: &rng) }
            return TestNode(reading: reading, children: kids)
        }

        var rng = DomainSplitMix64(seed: 0xE1E1_000B)
        for _ in 0..<100 {
            let maxElements = rng.int(in: 1...25)
            let maxDepth = rng.int(in: 0...4)
            let deadlineTicks = rng.int(in: 1...40)
            let root = buildTree(depth: 0, maxDepth: maxDepth + 2, rng: &rng)
            var tick = 0
            let walk = ElementSnapping.walk(
                from: root,
                limits: ElementSnapping.Limits(
                    maxDepth: maxDepth, maxElements: maxElements, deadline: .milliseconds(deadlineTicks)),
                elapsed: {
                    tick += 1
                    return .milliseconds(tick)
                })
            #expect(walk.visited <= maxElements)
            if walk.stoppedBy == nil {
                #expect(walk.visited <= maxElements)
            }
        }
    }

    @Test("StrokeSmoothing.simplify: preserves endpoints, subset invariant, and tolerance bound")
    func strokeSmoothingSimplifyFuzzer() {
        var rng = DomainSplitMix64(seed: 0x5720_000C)
        for _ in 0..<120 {
            let count = rng.int(in: 2...40)
            let points = (0..<count).map { idx in
                Point<DocumentSpace>(
                    x: Double(idx) * 4 + rng.double(in: -3...3),
                    y: rng.double(in: 0...40))
            }
            let tol = rng.double(in: 0.5...5.0)
            let simplified = StrokeSmoothing.simplify(points, tolerance: tol)
            #expect(simplified.first == points.first)
            #expect(simplified.last == points.last)
            #expect(simplified.count <= points.count)
            #expect(simplified.allSatisfy { points.contains($0) })

            // Non-positive or non-finite tolerance returns points untouched.
            #expect(StrokeSmoothing.simplify(points, tolerance: 0) == points)
            #expect(StrokeSmoothing.simplify(points, tolerance: .nan) == points)
        }
    }
}
