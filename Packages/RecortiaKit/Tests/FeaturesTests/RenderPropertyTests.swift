import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

/// The renderer has more than one way to draw a picture: a direct copy for the simplest one, a general
/// path, a path with a frame, a magnifier. Every path must give the same pixels, and none may show what the
/// person cut away. The pictures are random, and their annotations and frames are decoded by
/// `RandomDecoder`, so a new kind of either is drawn here without an edit.
@Suite("Rendering: every way to draw a picture gives the same pixels")
struct RenderPropertyTests {
    /// A document with its pixels, and one image it does not use yet.
    private struct Scene {
        var document: Document
        var sources: [AssetID: CGImage]
        var scale: Double
        let spare: AssetID

        /// Whether the edge of the picture is the edge of a pixel. Elsewhere a frame shows through that pixel.
        var endsOnPixels: Bool {
            let content = document.contentRect, scale = scale * document.resizeScale
            return [content.width, content.height].allSatisfy { ($0 * scale).rounded() == $0 * scale }
        }

        func rendered() -> Result<DecodedPixels, any Error> {
            Result {
                try ContainerInspector.pixels(of: RenderEngine.render(document, sources: sources, scale: scale))
            }
        }

        func base() -> Result<DecodedPixels, any Error> {
            Result {
                try ContainerInspector.pixels(of: RenderEngine.renderBase(document, sources: sources, scale: scale))
            }
        }
    }

    private struct Generator {
        var random: SplitMix64
        let decoder: RandomDecoder

        /// `numbers` are the ones a small picture can hold: the renderer refuses a negative width or no scale.
        init(seed: UInt64, numbers: [Double] = [0.5, 1, 2, 3.5, 6, 12, 19, 30]) throws {
            random = SplitMix64(seed: seed)
            decoder = try RandomDecoder(
                seed: seed, typesIn: "Packages/RecortiaKit/Sources/Domain", numbers: numbers)
        }

        mutating func chance(_ one: Int) -> Bool { Int.random(in: 1...one, using: &random) == 1 }
        mutating func pick<Item>(_ items: [Item]) -> Item { items[Int.random(in: 0..<items.count, using: &random)] }
        mutating func number(_ range: ClosedRange<Double>) -> Double {
            (Double.random(in: range, using: &random) * 4).rounded() / 4
        }

        mutating func image(_ width: Int, _ height: Int) throws -> CGImage {
            let isOpaque = chance(2)
            var bytes: [UInt8] = []
            for _ in 0..<width * height {
                let alpha: UInt8 = isOpaque ? 255 : pick([0, 90, 255, 255])
                bytes += (0..<3).map { _ in UInt8.random(in: 0...alpha, using: &random) } + [alpha]
            }
            return try ImageDecoder.canonicalize(
                ChartFixture.image(width: width, height: height, premultipliedRGBA: bytes)
            ).image
        }

        /// Half of the scenes are one untouched picture, the case the direct paths are for.
        mutating func scene(isFramed: Bool = true) throws -> Scene {
            let sizes = (0..<3).map { _ in
                PixelSize(width: Int.random(in: 6...36, using: &random), height: Int.random(in: 6...36, using: &random))
            }
            let infos = sizes.map { ImageAssetInfo(id: AssetID(), pixelSize: $0, origin: .imported) }
            var sources: [AssetID: CGImage] = [:]
            for info in infos { sources[info.id] = try image(info.pixelSize.width, info.pixelSize.height) }
            var document = Document(asset: infos[0])
            for info in infos { document.assets[info.id] = info }
            if chance(2) {
                document.canvasSize.width = max(1, document.canvasSize.width + pick([-3, -0.4, 0, 0.4, 5]))
                document.canvasSize.height = max(1, document.canvasSize.height + pick([-3, -0.4, 0, 0.4, 5]))
            }
            if chance(2) {
                document.layers[0].placement.translation = Point(x: number(-6...6), y: number(-6...6))
                document.layers[0].placement.scale = pick([0.5, 1, 1.25])
                document.layers[0].placement.rotation = pick([0, .pi / 2, 0.3])
                document.layers.append(
                    ImageLayer(
                        assetID: infos[1].id, placement: LayerPlacement(translation: Point(x: number(0...20), y: 3)),
                        opacity: pick([0.5, 1])))
            }
            if chance(2) {
                document.annotations = (0..<2).compactMap { _ in try? decoder.next(Annotation.self) }
                document.obfuscations = [try? decoder.next(CosmeticObfuscation.self)].compactMap { $0 }
            }
            if chance(3) { document.callouts = [try? decoder.next(Callout.self)].compactMap { $0 } }
            if chance(3) {
                var session = DocumentSession(document: document)
                _ = try? session.addSecureMask(
                    covering: Rect(x: number(0...10), y: number(0...10), width: 7.5, height: 6))
                document = session.document
            }
            if isFramed, chance(2) {
                document.presentation = try decoder.next(Presentation.self)
                if case .image = document.presentation.background {
                    document.presentation.background = .image(infos[2].id)
                }
            }
            return Scene(
                document: document, sources: sources, scale: pick([1, 1, 2, 0.5, 1.5]), spare: infos[2].id)
        }
    }

    /// What nobody can see, each added alone to a picture. `nil` where it would be seen.
    private static let unseen: [(name: String, add: @Sendable (Scene, Annotation?) -> Scene?)] = {
        let away = Rect<DocumentSpace>(x: 90_000, y: 90_000, width: 9, height: 9)
        func edit(_ change: @escaping @Sendable (inout Document) -> Bool) -> @Sendable (Scene, Annotation?) -> Scene? {
            { scene, _ in
                var changed = scene
                return change(&changed.document) ? changed : nil
            }
        }
        return [
            ("the same picture, drawn again", { scene, _ in scene }),
            (
                "a layer at zero opacity",
                { scene, _ in
                    var changed = scene
                    changed.document.layers.append(ImageLayer(assetID: scene.spare, opacity: 0))
                    return changed
                }
            ),
            (
                "an annotation at zero opacity",
                { scene, annotation in
                    guard var annotation, AnnotationRenderer.isDrawable(annotation) else { return nil }
                    annotation.style.opacity = 0
                    var changed = scene
                    changed.document.annotations.append(annotation)
                    return changed
                }
            ),
            (
                "an annotation off the canvas",
                edit {
                    $0.annotations.append(Annotation(kind: .rectangle(away), style: .default))
                    return true
                }
            ),
            (
                "a spotlight that dims nothing",
                edit {
                    $0.callouts.append(Callout(kind: .spotlight(Rect(x: 1, y: 1, width: 5, height: 5), dimOpacity: 0)))
                    return true
                }
            ),
            (
                "a magnifier off the canvas",
                edit {
                    let source = Rect<DocumentSpace>(x: 1, y: 1, width: 5, height: 5)
                    $0.callouts.append(Callout(kind: .magnifier(source: source, destination: away)))
                    return true
                }
            ),
            (
                "a cover off the canvas",
                edit {
                    $0.masks.append(SecureMask(outputRect: away, sourceRegions: [:], fill: .black))
                    return true
                }
            ),
            (
                "a blur off the canvas",
                edit {
                    $0.obfuscations.append(CosmeticObfuscation(rect: away, style: .blur(radius: 6)))
                    return true
                }
            ),
            (
                "a crop that cuts nothing",
                edit {
                    guard $0.crop == nil else { return false }
                    $0.crop = $0.canvasRect
                    return true
                }
            ),
            (
                "a source crop that cuts nothing",
                edit {
                    guard let size = $0.assets[$0.layers[0].assetID]?.pixelSize else { return false }
                    $0.layers[0].sourceCrop = PixelRect(x: 0, y: 0, width: size.width, height: size.height)
                    return true
                }
            ),
            (
                "a shadow without darkness",
                { scene, _ in
                    guard scene.document.presentation.shadow == nil, scene.endsOnPixels else { return nil }
                    var changed = scene
                    changed.document.presentation.shadow = Presentation.Shadow(radius: 3, offsetY: 2, opacity: 0.0001)
                    return changed
                }
            ),
            (
                "an inset without width",
                { scene, _ in
                    guard scene.document.presentation.inset == nil, scene.endsOnPixels else { return nil }
                    var changed = scene
                    changed.document.presentation.inset = Presentation.Inset(width: 0)
                    return changed
                }
            ),
        ]
    }()

    /// The largest difference of any channel; `nil` when one failed and the other did not, or the sizes differ.
    private func difference(
        _ one: Result<DecodedPixels, any Error>, _ other: Result<DecodedPixels, any Error>
    ) -> Int? {
        switch (one, other) {
        case (.failure, .failure): 0
        case (.success(let one), .success(let other)) where one.width == other.width && one.height == other.height:
            one.bytes == other.bytes ? 0 : zip(one.bytes, other.bytes).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
        default: nil
        }
    }

    @Test("What nobody can see changes no pixel", arguments: 0..<4)
    func unseenPartsChangeNothing(part: UInt64) throws {
        var make = try Generator(seed: 0xA11 + part)
        var drawn = 0
        for index in 0..<70 {
            let scene = try make.scene()
            let output = scene.rendered(), base = scene.base()
            if case .success = output { drawn += 1 }
            let annotation = try? make.decoder.next(Annotation.self)
            for (name, add) in Self.unseen {
                guard let changed = add(scene, annotation) else { continue }
                let differences = (difference(output, changed.rendered()), difference(base, changed.base()))
                // A picture in a frame is drawn once more, which rounds once more.
                #expect(
                    differences.0.map { $0 <= 2 } == true && differences.1.map { $0 <= 1 } == true,
                    """
                    picture \(index), \(name): output \(differences.0 as Any), base \(differences.1 as Any)
                    \(changed.document)
                    """)
            }
        }
        #expect(drawn > 35, "only \(drawn) of 70 pictures could be drawn")
    }

    @Test("The editor's base picture is the export of the same document")
    func baseIsTheOutput() throws {
        var make = try Generator(seed: 0xBA5E)
        for index in 0..<120 {
            var scene = try make.scene(isFramed: false)
            scene.document.annotations = []
            scene.document.callouts = []
            scene.document.canvasSize = Size(
                width: scene.document.canvasSize.width.rounded(), height: scene.document.canvasSize.height.rounded())
            scene.scale = scene.scale.rounded(.up)
            let found = difference(scene.rendered(), scene.base())
            #expect(found.map { $0 <= 1 } == true, "picture \(index): \(found as Any)")
        }
    }

    /// A number too large for a picture ends in an error or in a picture of the announced size, never in a
    /// crash, a wrong size or an endless loop.
    @Test("Numbers no picture needs are answered", .timeLimit(.minutes(5)), arguments: 0..<4)
    func extremeNumbersAreAnswered(part: UInt64) throws {
        var make = try Generator(seed: 0xE87 + part, numbers: RandomDecoder.extremeNumbers)
        for index in 0..<150 {
            var scene = try make.scene()
            if make.chance(3) { scene.document.crop = try? make.decoder.next(Rect<DocumentSpace>.self) }
            if make.chance(4) { scene.document.canvasSize = try make.decoder.next(Size<DocumentSpace>.self) }
            if make.chance(4) { scene.document.layers[0].placement = try make.decoder.next(LayerPlacement.self) }
            if make.chance(4) { scene.scale = make.pick(RandomDecoder.extremeNumbers) }
            guard case .success(let output) = scene.rendered() else { continue }
            let announced = scene.document.outputPixelSize(exportScale: scene.scale)
            #expect(PixelSize(width: output.width, height: output.height) == announced, "picture \(index)")
        }
    }

    /// A translucent stroke that crosses or touches itself is one coat of ink: no part of it is darker.
    @Test("A translucent annotation is one coat, wherever its parts overlap")
    func translucentInkIsOneCoat() throws {
        var make = try Generator(seed: 0xC0A7)
        let asset = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 80, height: 80), origin: .imported)
        let white = try ChartFixture.image(
            width: 80, height: 80, premultipliedRGBA: [UInt8](repeating: 255, count: 80 * 80 * 4))
        let source = try ImageDecoder.canonicalize(white).image
        var inked: Set<String> = []
        for index in 0..<400 {
            guard var annotation = try? make.decoder.next(Annotation.self) else { continue }
            // The number of a step and the outline of a text are a second ink, so that they can be read.
            switch annotation.kind {
            case .step: continue
            case .text(let text) where text.appearance == .outlined: continue
            default: break
            }
            let ink = UInt8.random(in: 60...200, using: &make.random)
            annotation.style.stroke = RGBA(r: 0, g: 0, b: 0, a: ink)
            annotation.style.fill = nil
            annotation.style.contrastOutline = nil
            annotation.style.opacity = make.pick([1, 0.6])
            var document = Document(asset: asset)
            document.annotations = [annotation]
            guard let image = try? RenderEngine.render(document, sources: [asset.id: source], scale: 1) else {
                continue
            }
            let darkest = try ContainerInspector.pixels(of: image).bytes.min() ?? 255
            let coat = 255 - Double(ink) * annotation.style.opacity
            #expect(
                Double(darkest) >= coat - 2, "annotation \(index), \(annotation.kind): \(darkest), one coat \(coat)")
            if Double(darkest) <= coat + 2 { inked.insert(String("\(annotation.kind)".prefix { $0 != "(" })) }
        }
        #expect(inked.count >= 6, "only these kinds left ink: \(inked.sorted())")
    }

    /// The app chooses the ink of a step's number. Whatever the step's style and color, and whatever is under
    /// it, two numbers differ by the contrast that large text needs.
    @Test("The number of a step can be read in every color, on every ground")
    func numbersCanBeRead() throws {
        var make = try Generator(seed: 0x4EAD)
        let size = 60
        let asset = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: size, height: size), origin: .imported)
        for index in 0..<300 {
            func level() -> UInt8 { UInt8.random(in: 0...255, using: &make.random) }
            let color = RGBA(r: level(), g: level(), b: level(), a: make.pick([255, 255, 128, 0]))
            let style = make.pick(Annotation.StepStyle.allCases)
            let ground = [make.pick([0, 128, 255]), level(), level(), 255]
            let source = try ImageDecoder.canonicalize(
                ChartFixture.image(
                    width: size, height: size,
                    premultipliedRGBA: Array(repeating: ground, count: size * size).flatMap { $0 })
            ).image
            let pictures = try [1, 8].map { number in
                var document = Document(asset: asset)
                document.annotations = [
                    Annotation(
                        kind: .step(center: Point(x: 30, y: 30), number: number, style: style),
                        style: Annotation.Style(stroke: color, lineWidth: 6))
                ]
                return try ContainerInspector.pixels(
                    of: RenderEngine.render(document, sources: [asset.id: source], scale: 1))
            }
            var strongest = 1.0
            for y in 0..<size {
                for x in 0..<size {
                    let inks = pictures.map { $0.pixel(x: x, y: y) }.map { RGBA(r: $0.r, g: $0.g, b: $0.b) }
                    guard inks[0] != inks[1] else { continue }
                    strongest = max(strongest, ContrastRatio(foreground: inks[0], background: inks[1])?.ratio ?? 1)
                }
            }
            #expect(strongest >= 3, "step \(index), \(style) in \(color) on \(ground): \(strongest)")
        }
    }

    /// Two pictures that differ only outside the crop give the same output: nothing that was cut away is
    /// read again by a magnifier, an effect or a frame.
    @Test("What was cropped away never reaches the output", arguments: 0..<3)
    func croppedPixelsNeverReachTheOutput(part: UInt64) throws {
        var make = try Generator(seed: 0xC209 + part)
        var drawn = 0
        for index in 0..<80 {
            let size = 64
            let asset = ImageAssetInfo(
                id: AssetID(), pixelSize: PixelSize(width: size, height: size), origin: .imported)
            var document = Document(asset: asset)
            let crop = Rect<DocumentSpace>(
                x: make.number(12...24), y: make.number(12...24), width: make.number(14...26),
                height: make.number(14...26))
            document.crop = crop
            document.presentation = make.chance(2) ? try make.decoder.next(Presentation.self) : .plain
            if case .image = document.presentation.background { document.presentation.background = .blurredCapture }
            document.annotations = [try? make.decoder.next(Annotation.self)].compactMap { $0 }
            document.obfuscations = [try? make.decoder.next(CosmeticObfuscation.self)].compactMap { $0 }
            document.callouts = [
                Callout(
                    kind: .magnifier(
                        source: Rect(x: make.number(0...50), y: make.number(0...50), width: 10, height: 8),
                        destination: Rect(x: crop.minX + 1, y: crop.minY + 1, width: 12, height: 10)))
            ]
            // Resampling at the crop edge may read a few pixels past it.
            let margin = 8.0
            let first = try make.image(size, size)
            var bytes = try ContainerInspector.pixels(of: first).bytes
            for y in 0..<size {
                for x in 0..<size
                where Double(x) < crop.minX - margin || Double(x) > crop.maxX + margin
                    || Double(y) < crop.minY - margin || Double(y) > crop.maxY + margin
                {
                    let i = (y * size + x) * 4
                    bytes.replaceSubrange(i..<i + 4, with: [UInt8.random(in: 0...255, using: &make.random), 0, 0, 255])
                }
            }
            let second = try ImageDecoder.canonicalize(
                ChartFixture.image(width: size, height: size, premultipliedRGBA: bytes)
            ).image
            let scale = make.pick([1, 2, 1.5])
            let outputs = [first, second].map {
                Scene(document: document, sources: [asset.id: $0], scale: scale, spare: asset.id).rendered()
            }
            if case .success = outputs[0] { drawn += 1 }
            #expect(difference(outputs[0], outputs[1]) == 0, "picture \(index), crop \(crop), \(document.callouts)")
        }
        #expect(drawn > 40, "only \(drawn) of 80 pictures could be drawn")
    }

    private func isSame(_ one: ChartFixture.Color, _ other: ChartFixture.Color) -> Bool {
        zip([one.r, one.g, one.b, one.a], [other.r, other.g, other.b, other.a])
            .allSatisfy { abs(Int($0) - Int($1)) <= 1 }
    }

    /// A frame goes around the picture and behind its transparent parts. Every opaque pixel stays as it was, and
    /// the shadow of the picture shows nowhere inside it.
    @Test("A frame never changes the picture inside it", arguments: 0..<3)
    func framesKeepThePicture(part: UInt64) throws {
        var make = try Generator(seed: 0xF2A3 + part)
        var compared = 0
        for index in 0..<90 {
            var scene = try make.scene(isFramed: false)
            scene.scale = scene.scale.rounded(.up)
            scene.document.canvasSize = Size(
                width: scene.document.canvasSize.width.rounded(), height: scene.document.canvasSize.height.rounded())
            guard case .success(let plain) = scene.rendered() else { continue }
            var frame = try make.decoder.next(Presentation.self)
            // These two are drawn over the picture, and a moved or scaled picture has other pixels.
            (frame.watermark, frame.border, frame.placement) = (nil, nil, .centered)
            if frame.centresOpaqueContent { frame.balancesContent = false }
            if case .image = frame.background { frame.background = .image(scene.spare) }
            scene.document.presentation = frame
            let origin = scene.document.outputFrame(exportScale: scene.scale)
            guard case .success(let framed) = scene.rendered() else { continue }
            scene.document.presentation.shadow = nil
            guard case .success(let shadowless) = scene.rendered() else { continue }
            #expect(shadowless.width == framed.width && shadowless.height == framed.height)
            let isOnPixels =
                origin.contentOriginX == origin.contentOriginX.rounded()
                && origin.contentOriginY == origin.contentOriginY.rounded()
            let rim = Int((frame.cornerRadius * scene.scale).rounded(.up)) + 1
            let left = Int(origin.contentOriginX), top = Int(origin.contentOriginY)
            for y in stride(from: rim, to: plain.height - rim, by: 1) {
                for x in stride(from: rim, to: plain.width - rim, by: 1) {
                    let after = framed.pixel(x: x + left, y: y + top)
                    let before = plain.pixel(x: x, y: y), unshaded = shadowless.pixel(x: x + left, y: y + top)
                    compared += 1
                    guard isSame(unshaded, after), !isOnPixels || before.a < 255 || isSame(before, after) else {
                        Issue.record(
                            """
                            picture \(index), pixel \(x),\(y): \(before) became \(after), and \(unshaded) without a shadow
                            \(frame)
                            \(scene.document)
                            """)
                        return
                    }
                }
            }
        }
        #expect(compared > 5_000, "only \(compared) pixels were compared")
    }
}
