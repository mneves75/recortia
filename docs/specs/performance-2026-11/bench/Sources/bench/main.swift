// Frozen multi-layer benchmark harness (swarm hillclimb 2026-11).
// One scenario per process so lifetime peak phys_footprint belongs to that scenario.
// Prints one JSON line with cpu_ms, wall_ms, peak_footprint_mb, bytes, and deterministic digest.
// Usage: bench <scenario> [iterations]
import CoreGraphics
import CryptoKit
import Darwin
import Domain
import Features
import Foundation
import Imaging
import MacPlatform
import RecortiaFixtures

struct Sample {
    var cpuMs: Double
    var wallMs: Double
}

func cpuNow() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    let user = Double(u.ru_utime.tv_sec) * 1000 + Double(u.ru_utime.tv_usec) / 1000
    let sys = Double(u.ru_stime.tv_sec) * 1000 + Double(u.ru_stime.tv_usec) / 1000
    return user + sys
}

func footprint() -> (current: Double, peak: Double) {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    guard ok == 0 else { return (0, 0) }
    return (
        Double(info.ri_phys_footprint) / 1_048_576,
        Double(info.ri_lifetime_max_phys_footprint) / 1_048_576
    )
}

func measure(_ n: Int, _ body: () async throws -> Void) async throws -> [Sample] {
    try await body()  // warm-up
    var out: [Sample] = []
    out.reserveCapacity(n)
    for _ in 0..<n {
        let c0 = cpuNow()
        let t0 = ContinuousClock.now
        try await body()
        let wall = ContinuousClock.now - t0
        let ms = Double(wall.components.seconds) * 1000 + Double(wall.components.attoseconds) / 1e15
        out.append(Sample(cpuMs: cpuNow() - c0, wallMs: ms))
    }
    return out
}

func median(_ xs: [Double]) -> Double {
    let s = xs.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Deterministic canonical sRGB premultipliedLast RGBA8 pixel SHA-256 of any CGImage.
func pixelSHA256(_ image: CGImage) -> String {
    let w = image.width
    let h = image.height
    var bytes = Data(count: w * h * 4)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    bytes.withUnsafeMutableBytes { buf in
        let ctx = CGContext(
            data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ).rawValue
        )!
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var hasher = SHA256()
    hasher.update(data: Data("\(w)x\(h):".utf8))
    hasher.update(data: bytes)
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

// MARK: Fixtures (deterministic)

func makeScreenImage() -> CGImage {
    try! SensitiveScreen.render(
        widthPoints: 2560, heightPoints: 1440, scale: 2, pointSize: 13, theme: .light,
        language: .english, layout: .denseColumns
    ).image  // 5120 x 2880, text-dense UI, like a Retina 5K capture
}

func makeSparseScreenImage() -> CGImage {
    // 5120 x 2880 light canvas with a central 1800 x 1000 dense sensitive table (~79% blank margins).
    let inner = try! SensitiveScreen.render(
        widthPoints: 900, heightPoints: 500, scale: 2, pointSize: 13, theme: .light,
        language: .english, layout: .denseColumns
    ).image
    let (w, h) = (5120, 2880)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
        bitmapInfo: CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ).rawValue
    )!
    ctx.setFillColor(CGColor(srgbRed: 0.97, green: 0.97, blue: 0.97, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.draw(inner, in: CGRect(x: (w - inner.width) / 2, y: (h - inner.height) / 2, width: inner.width, height: inner.height))
    return ctx.makeImage()!
}

func makeDisplayP3BGRA(_ source: CGImage) -> CGImage {
    let w = source.width
    let h = source.height
    let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: p3,
        bitmapInfo: CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ).rawValue
    )!
    ctx.setBlendMode(.copy)
    ctx.interpolationQuality = .none
    ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()!
}

func standardAnnotations(_ w: Double, _ h: Double) -> [Annotation] {
    let red = Annotation.Style(stroke: RGBA(r: 255, g: 40, b: 40), lineWidth: 6, opacity: 1)
    return [
        Annotation(kind: .arrow(start: Point(x: w * 0.1, y: h * 0.2), end: Point(x: w * 0.4, y: h * 0.35)), style: red),
        Annotation(
            kind: .arrow(
                start: Point(x: w * 0.6, y: h * 0.8), end: Point(x: w * 0.8, y: h * 0.5),
                control: Point(x: w * 0.75, y: h * 0.75)), style: red),
        Annotation(kind: .rectangle(Rect(x: w * 0.2, y: h * 0.5, width: w * 0.2, height: h * 0.1)), style: red),
        Annotation(kind: .ellipse(Rect(x: w * 0.55, y: h * 0.15, width: w * 0.15, height: h * 0.1)), style: red),
        Annotation(
            kind: .text(.init(origin: Point(x: w * 0.1, y: h * 0.7), string: "Review this value", fontSize: 48)),
            style: red),
        Annotation(kind: .step(center: Point(x: w * 0.9, y: h * 0.1), number: 1), style: red),
    ]
}

func translucentAnnotations(_ w: Double, _ h: Double) -> [Annotation] {
    let translucentRect = Annotation.Style(
        stroke: RGBA(r: 20, g: 120, b: 255), fill: RGBA(r: 20, g: 120, b: 255, a: 160), lineWidth: 6, opacity: 0.65)
    let strokePoints = (0..<12).map { i in
        Point<DocumentSpace>(x: w * (0.15 + Double(i) * 0.04), y: h * (0.3 + Double(i % 2) * 0.03))
    }
    return standardAnnotations(w, h) + [
        Annotation(kind: .highlighter(strokePoints, smoothed: true), style: .highlighter),
        Annotation(
            kind: .rectangle(Rect(x: w * 0.45, y: h * 0.62, width: w * 0.22, height: h * 0.12)),
            style: translucentRect),
    ]
}

func standardMasks(_ w: Double, _ h: Double) -> [Rect<DocumentSpace>] {
    [
        Rect(x: w * 0.05, y: h * 0.05, width: w * 0.25, height: 60),
        Rect(x: w * 0.5, y: h * 0.4, width: w * 0.3, height: 120),
        Rect(x: w * 0.3, y: h * 0.85, width: w * 0.4, height: 80),
    ]
}

struct Env {
    let store = ImageStore()
    var renderer: PrivacyRenderer { PrivacyRenderer(store: store) }
    var pipeline: ExportPipeline { ExportPipeline(renderer: renderer) }

    func session(
        _ image: CGImage, annotated: Bool, masked: Bool, withEffects: Bool = false
    ) async throws -> DocumentSession {
        let asset = await store.insert(try ImageDecoder.canonicalize(image), origin: .imported)
        var document = Document(asset: asset)
        let w = Double(asset.pixelSize.width)
        let h = Double(asset.pixelSize.height)
        if annotated {
            document.annotations = withEffects ? translucentAnnotations(w, h) : standardAnnotations(w, h)
        }
        if withEffects {
            document.obfuscations = [
                CosmeticObfuscation(
                    rect: Rect(x: 600, y: 400, width: 1200, height: 600), style: .blur(radius: 16)),
                CosmeticObfuscation(
                    rect: Rect(x: 2400, y: 1200, width: 1200, height: 600), style: .pixelate(blockSize: 12)),
            ]
            document.presentation = Presentation(
                background: .linearGradient(
                    from: RGBA(r: 99, g: 99, b: 102), to: RGBA(r: 44, g: 44, b: 46), angleDegrees: 135),
                padding: 64, cornerRadius: 24,
                shadow: .init(radius: 24, offsetY: 12, opacity: 0.35),
                border: .init(width: 4, color: RGBA(r: 255, g: 255, b: 255, a: 220)),
                watermark: .init(text: "CONFIDENTIAL BENCH", position: .bottomRight, opacity: 0.65, rotationDegrees: 0))
        }
        var session = DocumentSession(document: document)
        if masked {
            for r in standardMasks(w, h) {
                _ = try session.addSecureMask(covering: r)
            }
        }
        return session
    }
}

// MARK: Synthetic Sinks for export_auto_batch_5k

@MainActor
final class BenchExportAdapter: ExportService {
    let pipeline: ExportPipeline
    init(pipeline: ExportPipeline) { self.pipeline = pipeline }
    func makeSnapshot(of session: DocumentSession, options: ExportOptions, date: Date)
        async throws(ExportServiceError) -> ShareSnapshot
    {
        do { return try await pipeline.snapshot(of: session, options: options, date: date) } catch {
            throw ExportServiceError(.encodeFailed)
        }
    }
    func makeSnapshot(
        ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> ShareSnapshot {
        do {
            return try await pipeline.snapshot(
                ofPinned: image, exportID: exportID, privacyEpoch: privacyEpoch, options: options, date: date)
        } catch {
            throw ExportServiceError(.encodeFailed)
        }
    }
}

@MainActor
final class BenchClipboardSink: ClipboardSinkService {
    var lastBytes = Data()
    func write(_ snapshot: ShareSnapshot) throws(SinkError) { lastBytes = snapshot.bytes }
}

@MainActor
final class BenchFileSink: FileSinkService {
    var lastBytes = Data()
    func save(_ snapshot: ShareSnapshot, to url: URL, overwrite: Bool) async throws(SinkError) -> URL {
        lastBytes = snapshot.bytes
        return url
    }
    func saveUnique(_ snapshot: ShareSnapshot, in folder: URL) async throws(SinkError) -> URL {
        lastBytes = snapshot.bytes
        return folder.appendingPathComponent(snapshot.suggestedFilename)
    }
}

@MainActor
final class BenchDragSink: DragSinkService {
    func deliver(_ snapshot: ShareSnapshot, lease: ExportLease) async throws(SinkError) -> DragDeliveryOutcome {
        .delivered
    }
    func dismiss() {}
}

@MainActor
final class BenchPrintSink: PrintSinkService {
    func present(_ snapshot: ShareSnapshot) throws(SinkError) {}
}

@MainActor
final class BenchSaveFolders: SaveFolderService {
    let url = URL(fileURLWithPath: "/tmp/recortia-bench-auto-save")
    func resolveFolder(bookmark: Data) -> URL? { bookmark.isEmpty ? nil : url }
}

@MainActor
final class BenchGitHubUpload: GitHubUploadService {
    var lastBytes = Data()
    func upload(
        _ snapshot: ShareSnapshot, to destination: GitHubDestination, intent: UUID,
        isLive: @escaping @MainActor @Sendable () -> Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws(GitHubUploadFailure) -> URL {
        guard isLive(), isCurrent() else { throw .staleDocument }
        lastBytes = snapshot.bytes
        return URL(string: "https://github.com/\(destination.owner)/\(destination.repository)/blob/HEAD/screenshots/\(intent.uuidString.lowercased()).\(snapshot.format.fileExtension)")!
    }
}

@MainActor
final class BenchClock: FeatureClock {
    let fixedDate: Date
    init(fixedDate: Date) { self.fixedDate = fixedDate }
    func now() -> Date { fixedDate }
    func sleep(for duration: Duration) async throws {}
}

@MainActor
final class BenchPreferenceStorage: PreferenceStorage {
    var values: [String: Data] = [:]
    func preferenceData(forKey key: String) -> Data? { values[key] }
    func setPreferenceData(_ data: Data?, forKey key: String) { values[key] = data }
}

@MainActor
final class BenchPreferenceIntegrity: PreferenceIntegrityService {
    func seal(_ data: Data) -> Data? { Data(SHA256.hash(data: data)) }
    func verify(_ data: Data, seal: Data) -> Bool { Data(SHA256.hash(data: data)) == seal }
}

let exportDate = Date(timeIntervalSince1970: 1_790_000_000)

// MARK: Scenarios

let args = CommandLine.arguments
let scenario = args.count > 1 ? args[1] : "list"
let iterations = args.count > 2 ? Int(args[2])! : 5
var extraNum: [String: Double] = [:]
var extraStr: [String: String] = [:]
let env = Env()
var samples: [Sample] = []
var setup: (current: Double, peak: Double) = (0, 0)

switch scenario {
case "render_base_5k", "render_base_5k_masked":
    let screen = makeScreenImage()
    let s = try await env.session(screen, annotated: false, masked: scenario.hasSuffix("masked"))
    setup = footprint()
    var lastImage: CGImage?
    samples = try await measure(iterations) {
        lastImage = try await env.renderer.renderBase(s.document, scale: 1)
    }
    extraStr["digest"] = pixelSHA256(lastImage!)

case "render_effects_5k":
    let screen = makeScreenImage()
    let s = try await env.session(screen, annotated: true, masked: true, withEffects: true)
    setup = footprint()
    var lastImage: CGImage?
    samples = try await measure(iterations) {
        lastImage = try await env.renderer.render(s.document, scale: 1)
    }
    extraStr["digest"] = pixelSHA256(lastImage!)

case "export_png_5k", "export_auto_5k", "export_heic_5k", "export_jpeg_5k":
    let screen = makeScreenImage()
    let s = try await env.session(screen, annotated: true, masked: true)
    let options: ExportOptions =
        switch scenario {
        case "export_auto_5k": ExportOptions(automaticFormat: true)
        case "export_heic_5k": ExportOptions(format: .heic(quality: 0.8))
        case "export_jpeg_5k": ExportOptions(format: .jpeg(quality: 0.92))
        default: ExportOptions(format: .png)
        }
    setup = footprint()
    var lastSnap: ShareSnapshot?
    samples = try await measure(iterations) {
        lastSnap = try await env.pipeline.snapshot(of: s, options: options, date: exportDate)
    }
    let snap = lastSnap!
    extraNum["bytes"] = Double(snap.bytes.count)
    extraStr["format"] = snap.format.fileExtension
    if scenario == "export_png_5k" {
        let decoded = try ImageDecoder.decode(snap.bytes)
        extraStr["digest"] = pixelSHA256(decoded.image)
    } else if scenario == "export_auto_5k" {
        let decoded = try ImageDecoder.decode(snap.bytes)
        extraStr["digest"] = "\(snap.format.fileExtension):\(pixelSHA256(decoded.image))"
    } else {
        extraStr["digest"] = sha256Hex(snap.bytes)
    }

case "export_png_photo":
    let photo = try ChartFixture.photographic(width: 3024, height: 1964)
    let s = try await env.session(photo, annotated: true, masked: true)
    setup = footprint()
    var lastSnap: ShareSnapshot?
    samples = try await measure(iterations) {
        lastSnap = try await env.pipeline.snapshot(of: s, options: ExportOptions(format: .png), date: exportDate)
    }
    let snap = lastSnap!
    extraNum["bytes"] = Double(snap.bytes.count)
    let decoded = try ImageDecoder.decode(snap.bytes)
    extraStr["digest"] = pixelSHA256(decoded.image)

case "export_auto_batch_5k":
    let screen = makeScreenImage()
    let s = try await env.session(screen, annotated: true, masked: true)
    let (coordinator, plan, clipboard, files, upload) = await MainActor.run {
        let storage = BenchPreferenceStorage()
        let integrity = BenchPreferenceIntegrity()
        let settings = SettingsStore(storage: storage, integrity: integrity, encodesHEIC: true)
        settings.update {
            $0.autoCopy = true
            $0.autoSave = true
            $0.preferredSaveFolderBookmark = Data("bench-folder".utf8)
            $0.defaultExportFormat = .png
            $0.githubUpload = GitHubUploadPreferences(
                destination: GitHubDestination(owner: "bench-owner", repository: "bench-repo"), automatic: true)
        }
        let clipboard = BenchClipboardSink()
        let files = BenchFileSink()
        let upload = BenchGitHubUpload()
        let coordinator = ExportCoordinator(
            exporter: BenchExportAdapter(pipeline: env.pipeline),
            clipboard: clipboard, files: files, drag: BenchDragSink(), printer: BenchPrintSink(),
            folders: BenchSaveFolders(), clock: BenchClock(fixedDate: exportDate), settings: settings,
            upload: upload)
        let plan = coordinator.automaticExportPlan()
        return (coordinator, plan, clipboard, files, upload)
    }
    setup = footprint()
    var outcomeCount = 0
    samples = try await measure(iterations) {
        let outcomes = await coordinator.runAutomaticExports(plan, for: s, currentSession: { s })
        outcomeCount = outcomes.count
        precondition(outcomes.count == 3, "expected 3 automatic export outcomes, got \(outcomes)")
        precondition(outcomes.allSatisfy(\.didWrite), "automatic export failed: \(outcomes)")
    }
    let (cbBytes, fileBytes, upBytes) = await MainActor.run { (clipboard.lastBytes, files.lastBytes, upload.lastBytes) }
    extraNum["bytes"] = Double(cbBytes.count + fileBytes.count + upBytes.count)
    extraNum["outcomes"] = Double(outcomeCount)
    let d1 = pixelSHA256(try ImageDecoder.decode(cbBytes).image)
    let d2 = pixelSHA256(try ImageDecoder.decode(fileBytes).image)
    let d3 = pixelSHA256(try ImageDecoder.decode(upBytes).image)
    extraStr["digest"] = sha256Hex(Data("\(outcomeCount):\(d1):\(d2):\(d3)".utf8))

case "decode_png_5k":
    let screen = makeScreenImage()
    let s = try await env.session(screen, annotated: false, masked: false)
    let png = try await env.pipeline.snapshot(of: s, options: ExportOptions(format: .png), date: exportDate).bytes
    setup = footprint()
    var lastDecoded: DecodedImage?
    samples = try await measure(iterations) {
        lastDecoded = try ImageDecoder.decode(png)
    }
    extraNum["bytes_in"] = Double(png.count)
    extraStr["digest"] = pixelSHA256(lastDecoded!.image)

case "decode_jpeg_5k":
    let screen = makeScreenImage()
    let s = try await env.session(screen, annotated: false, masked: false)
    let jpeg = try await env.pipeline.snapshot(
        of: s, options: ExportOptions(format: .jpeg(quality: 0.92)), date: exportDate
    ).bytes
    setup = footprint()
    var lastDecoded: DecodedImage?
    samples = try await measure(iterations) {
        lastDecoded = try ImageDecoder.decode(jpeg)
    }
    extraNum["bytes_in"] = Double(jpeg.count)
    extraStr["digest"] = pixelSHA256(lastDecoded!.image)

case "canonicalize_5k":
    let screen = makeScreenImage()
    let canonicalSRGB = try ImageDecoder.canonicalize(screen).image
    let p3BGRA = makeDisplayP3BGRA(canonicalSRGB)
    setup = footprint()
    var outP3: DecodedImage?
    var outSRGB: DecodedImage?
    samples = try await measure(iterations) {
        outP3 = try ImageDecoder.canonicalize(p3BGRA)
        outSRGB = try ImageDecoder.canonicalize(canonicalSRGB)
    }
    let combined = "\(pixelSHA256(outP3!.image)):\(pixelSHA256(outSRGB!.image))"
    extraStr["digest"] = sha256Hex(Data(combined.utf8))

case "canvas_draw_5k":
    let screen = makeScreenImage()
    let s = try await env.session(screen, annotated: true, masked: true)
    let base = try await env.renderer.renderBase(s.document, scale: 1)
    let (vw, vh) = (2880, 1620)
    let ctx = CGContext(
        data: nil, width: vw, height: vh, bitsPerComponent: 8, bytesPerRow: vw * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ).rawValue
    )!
    let zoom = Double(vw) / Double(base.width)
    ctx.translateBy(x: 0, y: CGFloat(vh))
    ctx.scaleBy(x: zoom, y: -zoom)
    setup = footprint()
    let frames = 20
    samples = try await measure(iterations) {
        for _ in 0..<frames {
            try EditorCanvasRenderer.draw(s.document, base: base, calloutBase: base, in: ctx)
        }
    }
    samples = samples.map { Sample(cpuMs: $0.cpuMs / Double(frames), wallMs: $0.wallMs / Double(frames)) }
    extraStr["digest"] = pixelSHA256(ctx.makeImage()!)

case "pixel_sample_5k":
    let screen = makeScreenImage()
    let base = try ImageDecoder.canonicalize(screen).image
    let w = base.width
    let h = base.height
    let pointCoords: [(Int, Int)] = (0..<1000).map { i in
        ((i * 73 + 17) % w, (i * 41 + 29) % h)
    }
    let darkestCoords: [(Int, Int)] = (0..<20).map { i in
        ((i * 251 + 60) % w, (i * 137 + 60) % h)
    }
    setup = footprint()
    var lastBytes = Data()
    samples = try await measure(iterations) {
        var acc = Data()
        acc.reserveCapacity(1020 * 4)
        for (x, y) in pointCoords {
            let c = PixelSampler.color(atX: x, y: y, in: base)!
            acc.append(contentsOf: [c.r, c.g, c.b, c.a])
        }
        for (x, y) in darkestCoords {
            let c = await PixelSampler.darkestColor(centerX: x, y: y, in: base, side: 40)!
            acc.append(contentsOf: [c.r, c.g, c.b, c.a])
        }
        lastBytes = acc
    }
    extraStr["digest"] = sha256Hex(lastBytes)

case "scroll_stitch_vertical", "scroll_stitch_horizontal":
    let isHorizontal = scenario == "scroll_stitch_horizontal"
    let fixture = ScrollPageFixture(
        seed: 42, kind: .text, width: 1440, viewportHeight: 900, headerHeight: 80, footerHeight: 48,
        pageHeight: 5400, animated: true, noisy: true)
    // 15 deterministic frames: 14 monotonic forward steps of 260 px + 1 stationary repeat.
    let offsets = [0, 260, 520, 780, 1040, 1300, 1560, 1820, 1820, 2080, 2340, 2600, 2860, 3120, 3380]
    let frames: [CGImage] = offsets.enumerated().map { idx, off in
        isHorizontal ? fixture.horizontalFrame(offset: off, index: idx)! : fixture.frame(offset: off, index: idx)!
    }
    setup = footprint()
    var lastAssembled: CGImage?
    var accepted = 0
    samples = try await measure(iterations) {
        var stitcher = ScrollStitcher(limits: .default, direction: isHorizontal ? .horizontal : .vertical)
        for (idx, frame) in frames.enumerated() {
            _ = stitcher.append(frame, elapsed: .milliseconds(idx * 100))
        }
        accepted = stitcher.acceptedFrameCount
        lastAssembled = try stitcher.assemble()
    }
    extraNum["accepted_frames"] = Double(accepted)
    extraStr["digest"] = pixelSHA256(lastAssembled!)

case "scan_sensitive_5k", "scan_sensitive_5k_sparse":
    let screen = scenario == "scan_sensitive_5k" ? makeScreenImage() : makeSparseScreenImage()
    let asset = await env.store.insert(try ImageDecoder.canonicalize(screen), origin: .imported)
    setup = footprint()
    var lastRegions: [SensitiveRegion] = []
    samples = try await measure(iterations) {
        lastRegions = try await SensitiveTextScanner().sensitiveRegions(
            of: asset.id, in: env.store, pixelsPerPoint: 2, languages: [Locale.Language(identifier: "en-US")]
        )
    }
    let sortedBoxes = lastRegions
        .map {
            (
                $0.kind.rawValue, Int($0.rect.minY.rounded()), Int($0.rect.minX.rounded()),
                Int($0.rect.width.rounded()), Int($0.rect.height.rounded())
            )
        }
        .sorted { $0 < $1 }
        .map { "\($0.0):\($0.2),\($0.1),\($0.3),\($0.4)" }
        .joined(separator: ";")
    extraNum["regions"] = Double(lastRegions.count)
    extraStr["digest"] = "\(lastRegions.count):\(sha256Hex(Data(sortedBoxes.utf8)))"

default:
    print(
        """
        scenarios: render_base_5k render_base_5k_masked render_effects_5k \
        export_png_5k export_auto_5k export_heic_5k export_jpeg_5k export_png_photo export_auto_batch_5k \
        decode_png_5k decode_jpeg_5k canonicalize_5k canvas_draw_5k pixel_sample_5k \
        scroll_stitch_vertical scroll_stitch_horizontal scan_sensitive_5k scan_sensitive_5k_sparse
        """)
    exit(0)
}

let fp = footprint()
var result: [String: Any] = [
    "scenario": scenario,
    "n": samples.count,
    "cpu_ms_median": median(samples.map(\.cpuMs)),
    "wall_ms_median": median(samples.map(\.wallMs)),
    "cpu_ms_min": samples.map(\.cpuMs).min()!,
    "wall_ms_min": samples.map(\.wallMs).min()!,
    "peak_footprint_mb": fp.peak,
    "peak_over_setup_mb": max(0, fp.peak - setup.current),
    "setup_peak_mb": setup.peak,
]
for (k, v) in extraNum { result[k] = v }
for (k, v) in extraStr { result[k] = v }
let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
print(String(decoding: data, as: UTF8.self))
