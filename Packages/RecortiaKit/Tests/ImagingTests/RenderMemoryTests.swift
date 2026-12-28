import CoreGraphics
import Darwin
import Domain
import Foundation
import Testing

@testable import Imaging

/// The renderer refuses a picture whose buffers would take too much memory, before it allocates one. What it
/// expects must be what it takes: too little and a large picture takes all the memory there is, too much and
/// it refuses a picture that would fit. So each kind of picture is drawn in a process of its own, and macOS
/// says how much memory that took.
@Suite("A render takes the memory it was admitted with (SPEC §10)")
struct RenderMemoryTests {
    struct Scene: Codable, Sendable, CustomTestStringConvertible {
        enum Effect: String, Codable, CaseIterable { case none, blur, pixelate, erase }
        enum Way: String, Codable, CaseIterable { case base, output, framed }
        let effect: Effect
        let isMagnified: Bool
        let way: Way

        static let all = Effect.allCases.flatMap { effect in
            [false, true].flatMap { isMagnified in
                Way.allCases.map { Scene(effect: effect, isMagnified: isMagnified, way: $0) }
            }
        }

        var testDescription: String { "\(way), effect \(effect)\(isMagnified ? ", magnified" : "")" }
    }

    private static let width = 3_000, height = 2_000
    /// One raster of the picture.
    private static let raster = width * height * 4

    @Test("The expected memory is what the render takes", arguments: Scene.all)
    func expectedIsTaken(scene: Scene) async {
        await #expect(processExitsWith: .success) { [scene] in try Self.measure(scene) }
    }

    private static func measure(_ scene: Scene) throws {
        var document = Document(
            asset: ImageAssetInfo(
                id: AssetID(), pixelSize: PixelSize(width: width, height: height), origin: .imported))
        let canvas = document.canvasRect
        // Without these the picture is copied in one go, which takes less than any other way.
        let small = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 50, height: 50), origin: .imported)
        document.assets[small.id] = small
        document.layers.append(ImageLayer(assetID: small.id))
        document.masks = [
            SecureMask(
                outputRect: Rect(x: 0, y: 0, width: 60, height: 60), sourceRegions: [:], fill: RGBA(r: 0, g: 0, b: 0))
        ]
        let area = Rect<DocumentSpace>(x: 100, y: 100, width: canvas.width - 200, height: canvas.height - 200)
        let style: CosmeticObfuscation.Style? =
            switch scene.effect {
            case .none: nil
            case .blur: .blur(radius: 20)
            case .pixelate: .pixelate(blockSize: 20)
            case .erase: .erase
            }
        if let style { document.obfuscations = [CosmeticObfuscation(rect: area, style: style)] }
        if scene.isMagnified {
            let part = Rect<DocumentSpace>(x: 200, y: 200, width: area.width / 2, height: area.height / 2)
            document.callouts = [Callout(kind: .magnifier(source: part, destination: area))]
        }
        if scene.way == .framed { document.presentation.padding = 20 }
        let asset = try #require(document.layers.first?.assetID)
        let sources = [asset: try picture(width, height), small.id: try picture(50, 50)]
        func render(limit: Int) throws -> CGImage {
            scene.way == .base
                ? try RenderEngine.renderBase(document, sources: sources, scale: 1, limit: limit)
                : try RenderEngine.render(document, sources: sources, scale: 1, limit: limit)
        }

        let expected: Int
        do {
            _ = try render(limit: 1)
            Issue.record("a limit of one byte refuses nothing")
            return
        } catch RenderError.budgetExceeded(let bytes, _) {
            expected = bytes
        }
        let before = memory().now
        let image = try render(limit: RenderLimits.maxWorkingBytes)
        let taken = memory().peak - before
        #expect(image.width >= width)
        // The allocator keeps a freed buffer for a while, so the second blur or eraser adds to the first.
        let kept = scene.isMagnified && scene.effect != .none ? raster * 5 / 4 : 0
        // The frame is drawn when the effects have given their buffers back. Expecting both is safe.
        let returned = scene.way == .base ? 0 : raster * 3 / 2
        #expect(
            taken <= expected + kept + raster / 2, "\(scene): \(taken >> 20) MiB were taken, \(expected >> 20) expected"
        )
        #expect(
            expected <= taken + returned + raster / 2,
            "\(scene): \(expected >> 20) MiB were expected, \(taken >> 20) taken")
    }

    private static func picture(_ width: Int, _ height: Int) throws -> CGImage {
        let bytes = Data(repeating: 0x7F, count: width * height * 4) as CFData
        let provider = try #require(CGDataProvider(data: bytes))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        return try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    /// The memory of this process as macOS counts it, and the most it ever was.
    private static func memory() -> (now: Int, peak: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            unsafe pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                unsafe task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        #expect(result == KERN_SUCCESS)
        return (Int(info.phys_footprint), Int(info.ledger_phys_footprint_peak))
    }
}
