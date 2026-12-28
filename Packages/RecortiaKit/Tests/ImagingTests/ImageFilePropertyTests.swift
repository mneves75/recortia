import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

/// Image files come from anywhere, and exported ones go anywhere. These rules hold for every file: the same
/// pixels are the same picture however they are stored, what the app does not know changes nothing and goes
/// no further, and a damaged file is refused.
@Suite("Image files: any layout, any damage, nothing hidden")
struct ImageFilePropertyTests {
    /// Stands for whatever a file can hide: a name, a place, another picture.
    private static let hidden = Array("HIDDEN-NOTE-IN-FILE".utf8)

    private struct Dice {
        var random: SeededGenerator
        init(_ seed: UInt64) { random = SeededGenerator(seed: seed) }
        mutating func number(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }
        mutating func pick<Item>(_ items: [Item]) -> Item { items[number(0...items.count - 1)] }
        mutating func bytes(_ count: Int) -> [UInt8] {
            (0..<count).map { _ in UInt8.random(in: 0...255, using: &random) }
        }
    }

    // MARK: The same pixels are the same picture

    @Test("An image looks the same however its pixels are laid out in memory", arguments: 0..<4)
    func everyLayoutIsTheSamePicture(part: UInt64) throws {
        var dice = Dice(0xF0 + part)
        let spaces = [CGColorSpace.sRGB, CGColorSpace.sRGB, CGColorSpace.displayP3].compactMap(CGColorSpace.init(name:))
        let alphas: [CGImageAlphaInfo] = [
            .premultipliedLast, .premultipliedFirst, .noneSkipLast, .noneSkipFirst, .last, .first,
        ]
        for index in 0..<150 {
            let width = dice.number(1...19), height = dice.number(1...9)
            let rowBytes = width * 4 + dice.pick([0, 0, 0, 4, 16])
            let alpha = dice.pick(alphas), order = dice.pick([CGImageByteOrderInfo.order32Big, .order32Little])
            let decode = dice.pick([nil, nil, [1, 0, 1, 0, 1, 0, 0, 1], [0, 0.5, 0, 1, 0.25, 1, 0, 1] as [CGFloat]?])
            var bytes = dice.bytes(rowBytes * height)
            // A color above its alpha is no premultiplied pixel: every reader makes something else of it.
            if alpha == .premultipliedLast || alpha == .premultipliedFirst {
                let isLast = (alpha == .premultipliedLast) == (order == .order32Big)
                for pixel in stride(from: 0, to: bytes.count, by: 4) {
                    let limit = bytes[pixel + (isLast ? 3 : 0)]
                    for channel in 0..<4 where channel != (isLast ? 3 : 0) {
                        bytes[pixel + channel] = min(bytes[pixel + channel], limit)
                    }
                }
            }
            guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { continue }
            let whole = decode.withPointer { pointer in
                CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                    space: dice.pick(spaces), bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue | order.rawValue),
                    provider: provider, decode: pointer, shouldInterpolate: false, intent: .defaultIntent)
            }
            guard var image = whole else { continue }
            if dice.number(0...3) == 0 {
                let x = dice.number(0...width - 1), y = dice.number(0...height - 1)
                let part = CGRect(x: x, y: y, width: dice.number(1...width - x), height: dice.number(1...height - y))
                image = try #require(image.cropping(to: part))
            }
            // Drawn by Core Graphics, which knows every layout.
            let expected = try pixels(image), found = try pixels(ImageDecoder.canonicalize(image).image)
            let difference = zip(expected.bytes, found.bytes).map { abs(Int($0) - Int($1)) }.max() ?? 0
            #expect(
                expected.width == found.width && expected.height == found.height && difference <= 1,
                "image \(index): alpha \(alpha.rawValue), order \(order.rawValue), decode \(decode as Any), \(difference)"
            )
        }
    }

    @Test("A PNG export holds exactly the pixels it was made from, whatever number of colors they have")
    func exportedPixelsAreExact() throws {
        var dice = Dice(0xE4), palettes = 0
        for colors in [1, 2, 3, 4, 5, 15, 16, 17, 254, 255, 256, 257, 258, 1_000] {
            for isOpaque in [true, false] {
                // Long runs of one color, as in a screenshot, which the encoder stores with a palette.
                let width = 240, height = 100 + dice.number(0...3)
                let palette = (0..<colors).map { color -> [UInt8] in
                    let alpha: UInt8 = isOpaque || color % 3 > 0 ? 255 : 128
                    return [UInt8(color & 0x7F), UInt8(color >> 7), UInt8(color * 7 & 0x7F), alpha]
                }
                var bytes: [UInt8] = []
                var color = 0
                while bytes.count < width * height * 4 {
                    for _ in 0..<dice.number(12...24) { bytes += palette[color % colors] }
                    color += 1
                }
                let image = try ChartFixture.image(
                    width: width, height: height, premultipliedRGBA: Array(bytes.prefix(width * height * 4)))
                let encoded = try ExportEncoder.encode(image, options: ExportOptions(format: .png))
                let name = "\(colors) colors, opaque: \(isOpaque)"
                if encoded[encoded.startIndex + 25] == 3 { palettes += 1 }
                #expect(try ContainerInspector.decodePixels(encoded) == pixels(image), "\(name): other apps")
                #expect(try pixels(ImageDecoder.decode(encoded).image) == pixels(image), "\(name): opened again")
            }
        }
        #expect(palettes > 8, "only \(palettes) files had a palette")
    }

    // MARK: What the app does not know goes no further

    @Test("What a PNG file hides reaches neither the system decoder nor an export", arguments: 0..<3)
    func nothingHiddenInPNG(part: UInt64) throws {
        var dice = Dice(0xA2 + part)
        let unknown = ["tEXt", "zTXt", "iTXt", "iDOT", "pHYs", "tIME", "sPLT", "bKGD", "abCd", "prVt", "vpAg"]
        var read = 0
        for index in 0..<120 {
            let width = dice.number(1...30), height = dice.number(1...12)
            let original = try ImageDecoder.canonicalize(
                ChartFixture.image(
                    width: width, height: height,
                    premultipliedRGBA: dice.bytes(width * height).flatMap { [$0, $0 / 2, 0, 255] })
            ).image
            var chunks = Self.chunks(of: try ContainerCrafting.pngData(original))
            for _ in 0..<dice.number(0...3) {
                let place = dice.number(1...chunks.count - 1)
                // Between two parts of the image data nothing may stand; elsewhere anything can.
                guard chunks[place].type != "IDAT" || chunks[place - 1].type != "IDAT" else { continue }
                chunks.insert((dice.pick(unknown), Self.hidden + dice.bytes(dice.number(0...9))), at: place)
            }
            var file = ContainerCrafting.pngSignature + chunks.flatMap { ContainerCrafting.pngChunk($0.type, $0.body) }
            if dice.number(0...2) == 0 { file += Self.hidden }
            let data = Data(file)

            let toSystem = DecodePNGStructure.decodableBytes(data, layout: try DecodePNGStructure.layout(data))
            #expect(toSystem.range(of: Data(Self.hidden)) == nil, "file \(index): the system decoder reads it")
            let exported = try ExportContainerFilter.png(data)
            #expect(exported.range(of: Data(Self.hidden)) == nil, "file \(index): the export carries it")
            #expect(try pixels(ImageDecoder.decode(data).image) == pixels(original), "file \(index): other pixels")
            read += 1
        }
        #expect(read == 120)
    }

    @Test("What a JPEG file hides stays out of an export, or the file is refused", arguments: 0..<3)
    func nothingHiddenInJPEG(part: UInt64) throws {
        var dice = Dice(0xB3 + part)
        let image = try ChartFixture.colorChart(cell: 12)
        let plain = [UInt8](try ContainerCrafting.jpegData(image))
        var passed = 0
        for index in 0..<150 {
            var file = plain
            // Right after the start, where a segment always may stand.
            for _ in 0..<dice.number(1...2) {
                let prefix = dice.pick([
                    [], Array("JFIF\0".utf8), Array("JFIF\0\u{1}\u{1}\0\0H\0H\u{1}\u{1}".utf8), Array("Exif\0\0".utf8),
                ])
                let body = prefix + Self.hidden
                file.insert(
                    contentsOf: [0xFF, dice.pick([0xE0, 0xE1, 0xE3, 0xED, 0xEE, 0xEF, 0xFE])]
                        + [UInt8((body.count + 2) >> 8), UInt8((body.count + 2) & 0xFF)] + body, at: 2)
            }
            if dice.number(0...3) == 0 { file += Self.hidden }
            guard let exported = try? ExportContainerFilter.jpeg(Data(file)) else { continue }
            passed += 1
            #expect(exported.range(of: Data(Self.hidden)) == nil, "file \(index): the export carries it")
        }
        #expect(passed > 60)
    }

    // MARK: Damage

    @Test("A damaged file is refused, and never read past its end", arguments: 0..<4)
    func damagedFiles(part: UInt64) throws {
        var dice = Dice(0xC4 + part)
        let image = try ChartFixture.colorChart(cell: 6)
        let files = [
            [UInt8](try ContainerCrafting.pngData(image)), [UInt8](try ContainerCrafting.jpegData(image)),
            Self.serialized(Self.heic(tiles: 3)),
        ]
        for _ in 0..<700 {
            var file = dice.pick(files)
            for _ in 0..<dice.number(1...3) where !file.isEmpty {
                let at = dice.number(0...file.count - 1)
                switch dice.number(0...4) {
                case 0: file.removeSubrange(at...)
                case 1: file.removeSubrange(at..<min(file.count, at + dice.number(1...12)))
                case 2: file.insert(contentsOf: file[at..<min(file.count, at + dice.number(1...40))], at: at)
                case 3:
                    let extreme: [UInt8] = dice.pick([
                        [0, 0, 0, 0], [255, 255, 255, 255], [127, 255, 255, 255], [0, 0, 0, 1],
                    ])
                    for (offset, byte) in extreme.enumerated() where at + offset < file.count {
                        file[at + offset] = byte
                    }
                default: file[at] ^= UInt8(1 << dice.number(0...7))
                }
            }
            // Only that each of these returns: a read past the end stops the whole run.
            let data = Data(file)
            _ = try? ImageDecoder.decode(data)
            _ = try? ImageHeader.pixelSize(data)
            _ = try? ExportContainerFilter.png(data)
            _ = try? ExportContainerFilter.jpeg(data)
            _ = try? ExportContainerFilter.heic(data)
        }
    }

    @Test("Every image that can be opened can also be exported, whatever its shape")
    func openedImagesCanBeExported() throws {
        var dice = Dice(0xD5)
        let sides = [1, 2, 100, 5_000, 32_767, 32_768, 32_769, 60_000, 1_000_000, 40_000_000, Int(Int32.max), Int.max]
        var opened = 0
        for width in sides {
            for height in sides + [dice.number(1...50_000)] {
                let size = PixelSize(width: width, height: height)
                guard (try? ImageDecoder.checkDimensions(size)) != nil else { continue }
                opened += 1
                // Only the size counts here, so one gray bit for each pixel is enough.
                let rowBytes = width / 8 + 1
                let provider = try #require(CGDataProvider(data: Data(count: rowBytes * height) as CFData))
                let image = try #require(
                    CGImage(
                        width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: rowBytes,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider, decode: nil,
                        shouldInterpolate: false, intent: .defaultIntent))
                let asset = ImageAssetInfo(id: AssetID(), pixelSize: size, origin: .imported)
                let document = Document(asset: asset)
                #expect(throws: Never.self, "\(width) x \(height) can be opened, and not exported") {
                    try RenderEngine.checkBudget(
                        document, sources: [asset.id: image], outputSize: document.outputPixelSize(exportScale: 1),
                        map: .identity, presented: false, drawsCallouts: true)
                }
            }
        }
        #expect(opened > 20)
    }

    // MARK: One picture in a HEIC file

    private struct Box {
        var type: String
        /// What stands before the children, or the whole content.
        var body: [UInt8] = []
        var children: [Box] = []
    }

    @Test("A HEIC export holds its one picture and nothing else, or is refused", arguments: 0..<4)
    func nothingHiddenInHEIC(part: UInt64) throws {
        var dice = Dice(0xE6 + part)
        #expect(throws: Never.self) {
            for tiles in 1...4 { _ = try ExportContainerFilter.heic(Data(Self.serialized(Self.heic(tiles: tiles)))) }
        }
        for index in 0..<1_500 {
            var file = Self.heic(tiles: dice.number(1...4))
            var edits: [String] = []
            for _ in 0..<dice.number(1...2) { edits.append(Self.alter(&file, &dice)) }
            let data = Data(Self.serialized(file))
            guard let exported = try? ExportContainerFilter.heic(data) else { continue }
            #expect(exported.range(of: Data(Self.hidden)) == nil, "file \(index), \(edits): the export carries it")
            #expect(Self.otherPictures(in: file).isEmpty, "file \(index), \(edits): \(Self.otherPictures(in: file))")
        }
    }

    /// Adds, repeats, renames or shortens one box somewhere, or adds an item. Returns what it did.
    private static func alter(_ file: inout [Box], _ dice: inout Dice) -> String {
        var paths: [[Int]] = []
        func collect(_ boxes: [Box], _ path: [Int]) {
            for (index, box) in boxes.enumerated() {
                paths.append(path + [index])
                collect(box.children, path + [index])
            }
        }
        collect(file, [])
        let path = dice.pick(paths)
        func change(_ boxes: inout [Box], _ path: ArraySlice<Int>, _ edit: (inout [Box], Int) -> Void) {
            guard let first = path.first else { return }
            if path.count == 1 { return edit(&boxes, first) }
            change(&boxes[first].children, path.dropFirst(), edit)
        }
        let kind = dice.number(0...5)
        let newType = dice.pick(["free", "uuid", "Exif", "mime", "auxC", "thmb", "abcd", "udta", "infe", "iref"])
        let content = Self.hidden + dice.bytes(dice.number(0...5)), length = dice.number(0...9)
        var done = ""
        change(&file, path[...]) { boxes, index in
            switch kind {
            case 0:
                boxes.insert(Box(type: newType, body: content), at: index)
                done = "\(newType) before \(boxes[index + 1].type)"
            case 1:
                boxes.insert(boxes[index], at: index)
                done = "\(boxes[index].type) twice"
            case 2:
                boxes[index].body = Array(boxes[index].body.prefix(length))
                boxes[index].children = []
                done = "\(boxes[index].type) cut to \(length)"
            default: break
            }
        }
        guard done.isEmpty, let meta = file.firstIndex(where: { $0.type == "meta" }) else { return done }
        // A second picture, listed as it should be, and named by nothing or by another reference.
        let id = UInt8(dice.number(40...60)), itemType = dice.pick(["hvc1", "hvc1", "mime", "Exif"])
        for index in file[meta].children.indices
        where file[meta].children[index].type == "iinf" && file[meta].children[index].body.count > 5 {
            file[meta].children[index].children.append(
                Box(type: "infe", body: [2, 0, 0, 0, 0, id, 0, 0] + Array(itemType.utf8) + [0]))
            file[meta].children[index].body[5] += 1
        }
        guard kind == 5 else { return "item \(id)" }
        let reference = Box(type: dice.pick(["thmb", "auxl", "cdsc", "dimg"]), body: [0, id, 0, 1, 0, 1])
        if dice.number(0...1) == 0 {
            file[meta].children.append(Box(type: "iref", body: [0, 0, 0, 0], children: [reference]))
        } else if let iref = file[meta].children.firstIndex(where: { $0.type == "iref" }) {
            file[meta].children[iref].children.append(reference)
        }
        return "item \(id) by \(reference.type)"
    }

    /// The items that are not the primary picture or one of its tiles, and references of another kind.
    private static func otherPictures(in file: [Box]) -> [String] {
        let metas = file.filter { $0.type == "meta" }.flatMap(\.children)
        let items = metas.filter { $0.type == "iinf" }.flatMap(\.children).filter { $0.type == "infe" }
            .compactMap { $0.body.count > 5 ? $0.body[5] : nil }
        let references = metas.filter { $0.type == "iref" }.flatMap(\.children)
        let tiles = references.filter { $0.type == "dimg" && $0.body.prefix(2) == [0, 1] }
            .flatMap { stride(from: 5, to: $0.body.count, by: 2).map { [body = $0.body] in body[$0] } }
        return items.filter { $0 != 1 && !tiles.contains($0) }.map { "item \($0)" }
            + references.filter { $0.type != "dimg" }.map(\.type)
    }

    private static func heic(tiles: Int) -> [Box] {
        func item(_ id: Int, _ type: String) -> Box {
            Box(type: "infe", body: [2, 0, 0, 0, 0, UInt8(id), 0, 0] + Array(type.utf8) + [0])
        }
        let ids = (2..<tiles + 2)
        return [
            Box(type: "ftyp", body: Array("heic".utf8) + [0, 0, 0, 0] + Array("mif1heic".utf8)),
            Box(
                type: "meta", body: [0, 0, 0, 0],
                children: [
                    Box(type: "hdlr", body: [UInt8](repeating: 0, count: 21)),
                    Box(type: "pitm", body: [0, 0, 0, 0, 0, 1]),
                    Box(
                        type: "iinf", body: [0, 0, 0, 0, 0, UInt8(tiles + 1)],
                        children: [item(1, "grid")] + ids.map { item($0, "hvc1") }),
                    Box(
                        type: "iref", body: [0, 0, 0, 0],
                        children: [Box(type: "dimg", body: [0, 1, 0, UInt8(tiles)] + ids.flatMap { [0, UInt8($0)] })]),
                    Box(
                        type: "iprp",
                        children: [
                            Box(
                                type: "ipco",
                                children: [Box(type: "hvcC", body: [1]), Box(type: "ispe", body: [0, 0, 0, 0])]),
                            Box(type: "ipma", body: [0, 0, 0, 0, 0, 0, 0, 0]),
                        ]),
                    Box(type: "iloc", body: [0, 0, 0, 0, 0x44, 0, 0, 0]),
                ]),
            Box(type: "mdat", body: [1, 2, 3, 4]),
        ]
    }

    private static func serialized(_ boxes: [Box]) -> [UInt8] {
        boxes.flatMap { box in
            let content = box.body + serialized(box.children)
            return ContainerCrafting.bigEndian32(UInt32(content.count + 8)) + Array(box.type.utf8) + content
        }
    }

    private static func chunks(of png: Data) -> [(type: String, body: [UInt8])] {
        let bytes = [UInt8](png)
        var chunks: [(type: String, body: [UInt8])] = []
        var offset = 8
        while offset + 12 <= bytes.count {
            let length = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            chunks.append(
                (
                    String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self),
                    Array(bytes[offset + 8..<offset + 8 + length])
                ))
            offset += length + 12
        }
        return chunks
    }
}

extension [CGFloat]? {
    /// The decode array as Core Graphics takes it: nil, or the address of its first number.
    fileprivate func withPointer<Result>(_ body: (UnsafePointer<CGFloat>?) -> Result) -> Result {
        guard let self else { return body(nil) }
        return self.withUnsafeBufferPointer { body($0.baseAddress) }
    }
}
