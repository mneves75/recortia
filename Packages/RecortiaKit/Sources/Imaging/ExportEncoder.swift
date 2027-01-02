import Accelerate.vImage
import CoreGraphics
import Dispatch
import Domain
import Foundation
import ImageIO

// Only pure byte-scan and in-memory zlib deflate/CRC functions; no file or process APIs enter Imaging.
import func Darwin.memchr
import func Darwin.memcmp
import func Darwin.memcpy
import var zlib.Z_BUF_ERROR
import var zlib.Z_DEFAULT_STRATEGY
import var zlib.Z_DEFLATED
import var zlib.Z_FILTERED
import var zlib.Z_FINISH
import var zlib.Z_HUFFMAN_ONLY
import var zlib.Z_NO_FLUSH
import var zlib.Z_OK
import var zlib.Z_STREAM_END
import var zlib.Z_SYNC_FLUSH
import func zlib.adler32_combine
import func zlib.adler32_z
import func zlib.crc32_combine
import func zlib.crc32_z
import func zlib.deflate
import func zlib.deflateEnd
import func zlib.deflateInit2_
import struct zlib.z_stream
import func zlib.zlibVersion

public enum ExportError: Error, Equatable, Sendable {
    case invalidOptions(ExportOptionsError)
    case render(RenderError)
    case encodingFailed
}

/// What this Mac's ImageIO can encode, asked once per process.
public enum ExportCapabilities {
    /// Whether HEIC export is offered: Macs without an HEVC encoder leave it out of
    /// `CGImageDestinationCopyTypeIdentifiers`.
    public static let encodesHEIC: Bool = {
        let types = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return types.contains(ExportFormat.heic(quality: 1).utTypeIdentifier)
    }()
}

/// Encodes a sanitized raster as a fresh PNG, JPEG or HEIC and passes it through the container
/// allowlist. ImageIO adds metadata on its own (an `eXIf` chunk in PNG, Exif APP1 and
/// Photoshop APP13 in JPEG), so the allowlist is enforced on the encoded bytes.
enum ExportEncoder {
    /// The bytes and the format they are in: `options.format`, or what Automatic chose.
    static func encodeResolvingFormat(
        _ image: CGImage, options: ExportOptions, knownOpaque: Bool? = nil
    ) throws(ExportError)
        -> (bytes: Data, format: ExportFormat)
    {
        let opaque = try opaqueView(image, knownOpaque: knownOpaque)
        guard options.automaticFormat else {
            return (
                try encode(image, opaque: opaque, options.format, background: options.jpegBackground), options.format
            )
        }
        let png = try encode(image, opaque: opaque, .png, background: options.jpegBackground)
        // Under the floor no JPEG can win, and a translucent image keeps PNG, so no JPEG is encoded.
        guard png.count > AutomaticFormatRule.minimumPNGByteCount, opaque != nil else { return (png, .png) }
        let format = ExportFormat.jpeg(quality: AutomaticFormatRule.jpegQuality)
        let jpeg = try encode(image, opaque: opaque, format, background: options.jpegBackground)
        return AutomaticFormatRule.keepsJPEG(pngByteCount: png.count, jpegByteCount: jpeg.count)
            ? (jpeg, format) : (png, .png)
    }

    static func encode(_ image: CGImage, options: ExportOptions) throws(ExportError) -> Data {
        try encode(image, opaque: try opaqueView(image), options.format, background: options.jpegBackground)
    }

    private static func encode(
        _ image: CGImage, opaque: OpaqueView?, _ format: ExportFormat, background: RGBA
    ) throws(ExportError) -> Data {
        switch format {
        case .png:
            if let opaque, let pixels = opaque.pixels,
                let direct = DirectPNGEncoder.encodeOpaqueRGBX(
                    pixels, width: opaque.image.width, height: opaque.image.height,
                    bytesPerRow: opaque.image.bytesPerRow)
            {
                return direct
            }
            if opaque == nil, let direct = DirectPNGEncoder.encodeTranslucentCanonical(image) {
                return direct
            }
            let source = opaque?.image ?? image
            return try ExportContainerFilter.png(
                try imageIO(source, type: "public.png", properties: pngProperties(source, pixels: opaque?.pixels)))
        case .jpeg(let quality):
            let source = try lossySource(image, opaque: opaque, background: background)
            return try ExportContainerFilter.jpeg(
                try imageIO(
                    source, type: "public.jpeg", properties: [kCGImageDestinationLossyCompressionQuality: quality]))
        case .heic(let quality):
            let source = try lossySource(image, opaque: opaque, background: background)
            return try ExportContainerFilter.heic(
                try imageIO(
                    source, type: "public.heic", properties: [kCGImageDestinationLossyCompressionQuality: quality]))
        }
    }

    /// JPEG and HEIC have no alpha (FR-07). Compositing a canonical opaque raster over the
    /// background would redraw the same bytes into `RenderRaster.makeImage(opaque: true)`'s layout,
    /// which is exactly its opaque view, so that view is encoded instead.
    private static func lossySource(_ image: CGImage, opaque: OpaqueView?, background: RGBA) throws(ExportError)
        -> CGImage
    {
        guard background.isOpaque else { throw ExportError.invalidOptions(.translucentJPEGBackground) }
        if let opaque, opaque.pixels != nil { return opaque.image }
        return try flatten(image, on: background)
    }

    /// An opaque image seen without alpha. `pixels` are the bytes the opacity scan read, present
    /// only for the zero-copy view of a canonical `RenderRaster` image.
    struct OpaqueView {
        let image: CGImage
        let pixels: Data?
    }

    /// The same pixels without an alpha channel when every pixel is opaque, nil when one is not.
    /// At alpha 255 premultiplied color is straight color, so a canonical raster's view shares its
    /// bytes; any other layout with alpha is returned unchanged once found opaque.
    static func opaqueView(_ image: CGImage, knownOpaque: Bool? = nil) throws(ExportError) -> OpaqueView? {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return OpaqueView(image: image, pixels: nil)
        default: break
        }
        if knownOpaque == false { return nil }
        guard image.alphaInfo == .premultipliedLast, image.bitsPerComponent == 8, image.bitsPerPixel == 32,
            image.byteOrderInfo == .order32Big, let space = RenderRaster.colorSpace, image.colorSpace == space,
            let provider = image.dataProvider, let pixels = provider.data as Data?,
            let expectedBytes = image.width.multipliedReportingOverflow(by: 4).overflow
                ? nil : image.width * 4,
            image.bytesPerRow == expectedBytes,
            let totalBytes = expectedBytes.multipliedReportingOverflow(by: image.height).overflow
                ? nil : expectedBytes * image.height,
            pixels.count == totalBytes
        else { return try hasTransparency(image) ? nil : OpaqueView(image: image, pixels: nil) }
        guard
            knownOpaque == true
                || AlphaScan.isOpaque(pixels, width: image.width, height: image.height, bytesPerRow: image.bytesPerRow)
        else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        // `decode: nil` passes no pointer.
        guard
            let view = unsafe CGImage(
                width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: image.bytesPerRow, space: space, bitmapInfo: info, provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent)
        else { throw ExportError.encodingFailed }
        return OpaqueView(image: view, pixels: pixels)
    }

    /// ImageIO applies the PNG row-filter property only to images without alpha (an RGBA image
    /// encodes the same bytes whatever it says). Interface pixels compress smallest and fastest
    /// unfiltered; anything else gets Up, which measured no larger than the RGBA encoding on every
    /// probed photo, gradient and mixed screen. `pixels` are the image's bytes when already read.
    static func pngProperties(_ image: CGImage, pixels known: Data? = nil) -> [CFString: Any] {
        guard image.alphaInfo == .noneSkipLast, image.bitsPerComponent == 8, image.bitsPerPixel == 32,
            let pixels = known ?? image.dataProvider?.data as Data?
        else { return [:] }
        let unfiltered = PNGRowFilter.prefersUnfiltered(
            pixels, width: image.width, height: image.height, bytesPerRow: image.bytesPerRow)
        let filter = unfiltered ? IMAGEIO_PNG_FILTER_NONE : IMAGEIO_PNG_FILTER_UP
        return [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGCompressionFilter: filter]]
    }

    /// Whether any pixel is not fully opaque; an image without an alpha channel never is.
    static func hasTransparency(_ image: CGImage) throws(ExportError) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        do {
            return !(try RenderRaster(image: image)).isOpaque
        } catch {
            throw ExportError.encodingFailed
        }
    }

    /// JPEG and HEIC exports have no alpha: composite over the declared opaque background first (FR-07).
    static func flatten(_ image: CGImage, on background: RGBA) throws(ExportError) -> CGImage {
        guard background.isOpaque else { throw ExportError.invalidOptions(.translucentJPEGBackground) }
        return try redraw(image, on: background)
    }

    /// Redraws `image` pixel for pixel into a fresh premultiplied sRGB raster, so only what is
    /// visible survives: color under fully transparent pixels becomes zero (RED-02).
    static func redraw(_ image: CGImage) throws(ExportError) -> CGImage {
        try redraw(image, on: nil)
    }

    private static func redraw(_ image: CGImage, on background: RGBA?) throws(ExportError) -> CGImage {
        do {
            var raster = try RenderRaster(width: image.width, height: image.height)
            if let background { raster.fill(raster.bounds, with: background) }
            try raster.withContext { context in
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            guard let drawn = raster.makeImage(opaque: background != nil) else { throw ExportError.encodingFailed }
            return drawn
        } catch let error as ExportError {
            throw error
        } catch {
            throw ExportError.encodingFailed
        }
    }

    private static func imageIO(_ image: CGImage, type: String, properties: [CFString: Any]) throws(ExportError) -> Data
    {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
            throw ExportError.encodingFailed
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ExportError.encodingFailed }
        return data as Data
    }
}

/// Automatic format (FR-07): a JPEG replaces the PNG only when the PNG is over 0.5 MB and more
/// than 4× the JPEG, or over 2 MB and more than 2× the JPEG. Sizes are decimal megabytes.
enum AutomaticFormatRule {
    static let jpegQuality = 0.92
    static let minimumPNGByteCount = 500_000

    static func keepsJPEG(pngByteCount png: Int, jpegByteCount jpeg: Int) -> Bool {
        (png > minimumPNGByteCount && png > 4 * jpeg) || (png > 2_000_000 && png > 2 * jpeg)
    }
}

/// Byte-level container allowlist for exports (RED-02). Anything not needed to decode and color
/// the pixels is dropped: text chunks, Exif, XMP, IPTC, comments, timestamps, thumbnails.
enum ExportContainerFilter {
    static let pngChunks: Set<String> = ["IHDR", "PLTE", "tRNS", "sRGB", "iCCP", "gAMA", "cHRM", "IDAT", "IEND"]

    static func png(_ data: Data) throws(ExportError) -> Data {
        let reader = DecodeByteReader(data: data)
        guard DecodeFormat.sniff(data) == .png else { throw ExportError.encodingFailed }
        var output = Data(DecodeFormat.pngSignature)
        var offset = 8
        var types: [String] = []
        while offset + 12 <= reader.count {
            let length = Int(reader.uint32(offset))
            let end = offset + 12 + length
            guard length <= 0x7FFF_FFFF, end <= reader.count else { throw ExportError.encodingFailed }
            let type = String(decoding: reader.slice((offset + 4)..<(offset + 8)), as: UTF8.self)
            guard DecodeCRC32.checksum(reader.slice((offset + 4)..<(end - 4))) == reader.uint32(end - 4) else {
                throw ExportError.encodingFailed
            }
            if pngChunks.contains(type) {
                output.append(reader.slice(offset..<end))
                types.append(type)
            }
            offset = end
            if type == "IEND" { break }
        }
        guard types.first == "IHDR", types.last == "IEND", types.contains("IDAT") else {
            throw ExportError.encodingFailed
        }
        return output
    }

    /// Keeps SOI, JFIF APP0, ICC APP2, DQT, SOFn, DHT, DRI, and a single baseline scan through EOI.
    static func jpeg(_ data: Data) throws(ExportError) -> Data {
        let reader = DecodeByteReader(data: data)
        guard reader.count >= 4, reader.byte(0) == 0xFF, reader.byte(1) == 0xD8 else {
            throw ExportError.encodingFailed
        }
        var output = Data([0xFF, 0xD8])
        var offset = 2
        while true {
            guard offset + 4 <= reader.count, reader.byte(offset) == 0xFF else { throw ExportError.encodingFailed }
            let marker = reader.byte(offset + 1)
            let length = reader.uint16(offset + 2)
            let end = offset + 2 + length
            guard length >= 2, end <= reader.count else { throw ExportError.encodingFailed }
            let payload = reader.slice((offset + 4)..<end)
            if marker == 0xDA {
                try verifySingleScan(reader, from: end)
                output.append(reader.slice(offset..<reader.count))
                return output
            }
            if keeps(marker: marker, payload: payload) { output.append(reader.slice(offset..<end)) }
            offset = end
        }
    }

    /// ISOBMFF boxes a HEIC export may hold: the file, its `meta` box, and the item properties.
    static let heicFileBoxes: Set<String> = ["ftyp", "meta", "mdat"]
    static let heicMetaBoxes: Set<String> = ["hdlr", "dinf", "pitm", "iinf", "iref", "iprp", "iloc", "idat"]
    static let heicPropertyBoxes: Set<String> = [
        "hvcC", "ispe", "colr", "pixi", "irot", "imir", "clap", "clli", "mdcv",
    ]
    /// Image items only: no `Exif`, `mime` (XMP) or `uri ` item can carry metadata.
    static let heicItemTypes: Set<String> = ["hvc1", "grid"]

    /// ImageIO writes no metadata item for an image without properties, so nothing is stripped:
    /// the bytes are checked against the allowlists and refused, never passed, when anything else
    /// appears. Rewriting ISOBMFF would mean recomputing every item offset in `iloc`.
    static func heic(_ data: Data) throws(ExportError) -> Data {
        let reader = DecodeByteReader(data: data)
        let file = try isoBoxes(reader, in: 0..<reader.count)
        guard file.first?.type == "ftyp", Set(file.map(\.type)).isSubset(of: heicFileBoxes),
            file.filter({ $0.type == "meta" }).count == 1, file.contains(where: { $0.type == "mdat" }),
            let meta = file.first(where: { $0.type == "meta" }), meta.body.count >= 4
        else { throw ExportError.encodingFailed }
        // `meta` is a full box: a version and flags word precede its children.
        let children = try isoBoxes(reader, in: (meta.body.lowerBound + 4)..<meta.body.upperBound)
        // ISOBMFF allows each of these once per `meta`; a second `iref` or `iinf` would go unread.
        let childTypes = children.map(\.type)
        guard Set(childTypes).isSubset(of: heicMetaBoxes), Set(childTypes).count == childTypes.count,
            let iinf = children.first(where: { $0.type == "iinf" }),
            let iprp = children.first(where: { $0.type == "iprp" }),
            let pitm = children.first(where: { $0.type == "pitm" })
        else { throw ExportError.encodingFailed }
        let items = try checkItems(reader, iinf: iinf.body)
        try checkPicture(
            reader, items: items, primary: try primaryItem(reader, pitm: pitm.body),
            iref: children.first(where: { $0.type == "iref" })?.body)
        for container in try isoBoxes(reader, in: iprp.body) {
            switch container.type {
            case "ipco":
                let properties = try isoBoxes(reader, in: container.body)
                guard Set(properties.map(\.type)).isSubset(of: heicPropertyBoxes) else {
                    throw ExportError.encodingFailed
                }
            case "ipma": break
            default: throw ExportError.encodingFailed
            }
        }
        return data
    }

    /// The file holds one picture: the primary item, and when it is a `grid`, the `hvc1` tiles it
    /// names through its one `dimg` (a reader composes the grid from the first, so a later one is
    /// a picture of its own). A thumbnail (`thmb`), any other reference, or an item nothing
    /// reaches from the primary one (a second picture) is refused.
    private static func checkPicture(
        _ reader: DecodeByteReader, items: [Int: String], primary: Int, iref: Range<Int>?
    ) throws(ExportError) {
        guard let primaryType = items[primary] else { throw ExportError.encodingFailed }
        var picture: Set<Int> = [primary]
        if let iref {
            guard iref.count >= 4 else { throw ExportError.encodingFailed }
            let idSize = reader.byte(iref.lowerBound) == 0 ? 2 : 4
            let references = try isoBoxes(reader, in: (iref.lowerBound + 4)..<iref.upperBound)
            guard references.count <= 1 else { throw ExportError.encodingFailed }
            for reference in references {
                guard reference.type == "dimg", primaryType == "grid", reference.body.count >= idSize + 2,
                    itemID(reader, at: reference.body.lowerBound, size: idSize) == primary
                else { throw ExportError.encodingFailed }
                let count = reader.uint16(reference.body.lowerBound + idSize)
                let first = reference.body.lowerBound + idSize + 2
                let (tileBytes, countOverflow) = count.multipliedReportingOverflow(by: idSize)
                let (expectedEnd, endOverflow) = first.addingReportingOverflow(tileBytes)
                guard !countOverflow, !endOverflow, expectedEnd == reference.body.upperBound else {
                    throw ExportError.encodingFailed
                }
                for index in 0..<count {
                    let tile = itemID(reader, at: first + index * idSize, size: idSize)
                    guard tile != primary, items[tile] == "hvc1", picture.insert(tile).inserted else {
                        throw ExportError.encodingFailed
                    }
                }
            }
        }
        guard Set(items.keys) == picture else { throw ExportError.encodingFailed }
    }

    /// `pitm` is a full box: version 0 names the item in 2 bytes, later versions in 4.
    private static func primaryItem(_ reader: DecodeByteReader, pitm: Range<Int>) throws(ExportError) -> Int {
        guard pitm.count >= 6 else { throw ExportError.encodingFailed }
        let size = reader.byte(pitm.lowerBound) == 0 ? 2 : 4
        guard pitm.count == 4 + size else { throw ExportError.encodingFailed }
        return itemID(reader, at: pitm.lowerBound + 4, size: size)
    }

    private static func itemID(_ reader: DecodeByteReader, at offset: Int, size: Int) -> Int {
        size == 2 ? reader.uint16(offset) : Int(reader.uint32(offset))
    }

    /// Every `infe` (version 2 or 3, which name their item type) is an image item; returns each
    /// item's ID and type.
    private static func checkItems(_ reader: DecodeByteReader, iinf: Range<Int>) throws(ExportError) -> [Int: String] {
        guard iinf.count >= 4 else { throw ExportError.encodingFailed }
        let version = reader.byte(iinf.lowerBound)
        let countSize = version == 0 ? 2 : 4
        guard iinf.count >= 4 + countSize else { throw ExportError.encodingFailed }
        let declaredCount = itemID(reader, at: iinf.lowerBound + 4, size: countSize)
        let entries = try isoBoxes(reader, in: (iinf.lowerBound + 4 + countSize)..<iinf.upperBound)
        guard !entries.isEmpty, entries.count == declaredCount else { throw ExportError.encodingFailed }
        var items: [Int: String] = [:]
        for entry in entries {
            guard entry.type == "infe", entry.body.count >= 12 else { throw ExportError.encodingFailed }
            let entryVersion = reader.byte(entry.body.lowerBound)
            guard entryVersion == 2 || entryVersion == 3 else { throw ExportError.encodingFailed }
            // version, flags, item ID (2 or 4 bytes), protection index (2), item type (4).
            let idSize = entryVersion == 2 ? 2 : 4
            let typeOffset = entry.body.lowerBound + 4 + idSize + 2
            guard typeOffset + 4 <= entry.body.upperBound else { throw ExportError.encodingFailed }
            let nameOffset = typeOffset + 4
            let nameLength = entry.body.upperBound - nameOffset
            guard nameLength == 0 || (nameLength == 1 && reader.byte(nameOffset) == 0) else {
                throw ExportError.encodingFailed
            }
            let type = String(decoding: reader.slice(typeOffset..<(typeOffset + 4)), as: UTF8.self)
            let id = itemID(reader, at: entry.body.lowerBound + 4, size: idSize)
            guard heicItemTypes.contains(type), items.updateValue(type, forKey: id) == nil else {
                throw ExportError.encodingFailed
            }
        }
        return items
    }

    private static let maxISOBoxes = 4_096

    /// The boxes that exactly tile `range`: each one's type and body (after its header).
    private static func isoBoxes(_ reader: DecodeByteReader, in range: Range<Int>) throws(ExportError)
        -> [(type: String, body: Range<Int>)]
    {
        var boxes: [(type: String, body: Range<Int>)] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            guard boxes.count < maxISOBoxes, offset + 8 <= range.upperBound else {
                throw ExportError.encodingFailed
            }
            let size32 = Int(reader.uint32(offset))
            let type = String(decoding: reader.slice((offset + 4)..<(offset + 8)), as: UTF8.self)
            var header = 8
            let size: Int
            switch size32 {
            case 0: size = range.upperBound - offset
            case 1:
                guard offset + 16 <= range.upperBound else { throw ExportError.encodingFailed }
                let large = (UInt64(reader.uint32(offset + 8)) << 32) | UInt64(reader.uint32(offset + 12))
                guard large <= UInt64(range.upperBound - offset) else { throw ExportError.encodingFailed }
                size = Int(large)
                header = 16
            default: size = size32
            }
            guard size >= header, size <= range.upperBound - offset else { throw ExportError.encodingFailed }
            boxes.append((type, (offset + header)..<(offset + size)))
            offset += size
        }
        return boxes
    }

    private static func keeps(marker: UInt8, payload: Data) -> Bool {
        switch marker {
        case 0xE0:
            payload.count == 14 && payload.starts(with: Array("JFIF\0".utf8))
                && payload[payload.startIndex + 12] == 0 && payload[payload.startIndex + 13] == 0
        case 0xE2: payload.starts(with: Array("ICC_PROFILE\0".utf8))
        case 0xDB, 0xC4, 0xDD: true
        case 0xC0...0xCF: marker != 0xC8 && marker != 0xCC
        default: false
        }
    }

    /// After SOS only entropy-coded data, byte stuffing, restart markers, and a final EOI may
    /// follow; a second scan or any metadata marker is refused rather than passed through.
    private static func verifySingleScan(_ reader: DecodeByteReader, from start: Int) throws(ExportError) {
        guard reader.count >= start + 2, reader.byte(reader.count - 2) == 0xFF, reader.byte(reader.count - 1) == 0xD9
        else { throw ExportError.encodingFailed }
        let last = reader.count - 2
        let valid = unsafe reader.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return start == last }
            var i = start
            // Invariant: `i < last == reader.count - 2`, so `hit + 1 <= last < reader.count`.
            while i < last {
                guard let found = unsafe memchr(base + i, 0xFF, last - i) else { return true }
                let hit = unsafe base.distance(to: found)
                let next = unsafe raw[hit + 1]
                guard next == 0x00 || next == 0xFF || (0xD0...0xD7).contains(next) else { return false }
                i = hit + (next == 0xFF ? 1 : 2)
            }
            return true
        }
        guard valid else { throw ExportError.encodingFailed }
    }
}

enum AlphaScan {
    /// Whether every alpha byte (the fourth of each 32-bit pixel) is 255. False for a buffer smaller
    /// than the rows it describes.
    static func isOpaque(_ bytes: Data, width: Int, height: Int, bytesPerRow: Int) -> Bool {
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !rowOverflow, bytesPerRow >= rowBytes,
            case let (start, o1) = (height - 1).multipliedReportingOverflow(by: bytesPerRow), !o1,
            case let (needed, o2) = start.addingReportingOverflow(rowBytes), !o2, bytes.count >= needed
        else { return false }
        // Eight bytes (two pixels) per load; the alpha bytes are bits 24-31 and 56-63 of a
        // little-endian word. Invariant: every load ends at or before `base + rowBytes`, which the
        // guard keeps inside the buffer.
        let alphas: UInt64 = 0xFF00_0000_FF00_0000
        return unsafe bytes.withUnsafeBytes { buffer in
            let packed = bytesPerRow == rowBytes
            let effectiveRows = packed ? 1 : height
            let effectiveRowBytes = packed ? rowBytes * height : rowBytes
            for row in 0..<effectiveRows {
                let base = row * bytesPerRow
                let rowEnd = base + effectiveRowBytes
                var i = base
                while i + 32 <= rowEnd {
                    let w0 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                    let w1 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self))
                    let w2 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self))
                    let w3 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self))
                    if ((w0 & w1 & w2 & w3) & alphas) != alphas { return false }
                    i += 32
                }
                while i + 8 <= rowEnd {
                    let w = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                    if (w & alphas) != alphas { return false }
                    i += 8
                }
                if i < rowEnd, unsafe buffer[i + 3] != 255 { return false }
            }
            return true
        }
    }
}

enum PNGRowFilter {
    enum Profile: Equatable {
        /// Mostly flat runs (UI, text, code): unfiltered rows compress fastest and smallest.
        case interface
        /// Low horizontal and vertical pixel repetition (photos): Up filter + Huffman-only deflate.
        case photographic
        /// Gradients or mixed UI/photo content: Up filter + filtered LZ77 deflate.
        case mixed
    }

    /// Classifies a 32-bit RGBX buffer sampled every eighth row. Falls back to `.mixed` for a
    /// buffer smaller than the rows it describes.
    static func classify(_ bytes: Data, width: Int, height: Int, bytesPerRow: Int) -> Profile {
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard width > 1, height > 0, !rowOverflow, bytesPerRow >= rowBytes,
            case let (start, o1) = (height - 1).multipliedReportingOverflow(by: bytesPerRow), !o1,
            case let (needed, o2) = start.addingReportingOverflow(rowBytes), !o2, bytes.count >= needed
        else { return .mixed }
        @inline(__always)
        func step(_ a: UInt8, _ b: UInt8) -> UInt8 { a > b ? a - b : b - a }
        var sameLeft = 0
        var sameUp = 0
        var smooth = 0
        var totalLeft = 0
        var totalUp = 0
        unsafe bytes.withUnsafeBytes { raw in
            var row = 0
            while row < height {
                let base = row * bytesPerRow
                var prevPixel =
                    UInt32(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: base, as: UInt32.self)) & 0x00FF_FFFF
                var i = base + 4
                let rowEnd = base + rowBytes
                while i < rowEnd {
                    let curPixel =
                        UInt32(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt32.self)) & 0x00FF_FFFF
                    if curPixel == prevPixel {
                        sameLeft += 1
                    } else {
                        let d0 = step(UInt8(truncatingIfNeeded: curPixel), UInt8(truncatingIfNeeded: prevPixel))
                        let d1 = step(
                            UInt8(truncatingIfNeeded: curPixel >> 8), UInt8(truncatingIfNeeded: prevPixel >> 8))
                        let d2 = step(
                            UInt8(truncatingIfNeeded: curPixel >> 16), UInt8(truncatingIfNeeded: prevPixel >> 16))
                        if max(d0, max(d1, d2)) <= 2 { smooth += 1 }
                    }
                    prevPixel = curPixel
                    i += 4
                }
                totalLeft += width - 1
                if row > 0 {
                    let prev = (row - 1) * bytesPerRow
                    var x = 0
                    while x < rowBytes {
                        let pCur =
                            UInt32(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: base + x, as: UInt32.self))
                            & 0x00FF_FFFF
                        let pUp =
                            UInt32(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: prev + x, as: UInt32.self))
                            & 0x00FF_FFFF
                        if pCur == pUp { sameUp += 1 }
                        x += 4
                    }
                    totalUp += width
                }
                row += 8
            }
        }
        if sameLeft * 10 >= totalLeft * 9 && smooth * 4 <= totalLeft - sameLeft { return .interface }
        if totalUp > 0, sameLeft * 10 < totalLeft, sameUp * 10 < totalUp { return .photographic }
        return .mixed
    }

    /// Whether a 32-bit RGBX buffer looks like interface content. False for a short buffer.
    static func prefersUnfiltered(_ bytes: Data, width: Int, height: Int, bytesPerRow: Int) -> Bool {
        classify(bytes, width: width, height: height, bytesPerRow: bytesPerRow) == .interface
    }
}

/// Direct lossless PNG encoder for opaque canonical 8-bit sRGB RGBX rasters. Streams 64-row strips
/// through `vImage` + SIMD row filtering + `zlib` `deflate` (~2.5 MB scratch on 5K) and writes only
/// allowlisted chunks (`IHDR`, `sRGB`, optional `PLTE`, `IDAT`, `IEND`), bypassing ImageIO's PNG
/// writer and subsequent container re-parse/re-CRC. Returns nil to fall back to ImageIO when the
/// buffer is not tightly packed or any zlib/vImage limit is exceeded.
enum DirectPNGEncoder {
    /// Minimum pixel count for indexed color-type-3 palette PNG to amortize `PLTE` overhead.
    static let minimumPalettePixels = 512
    private static let stripRows = 64
    private static let parallelMinPixels = 262_144
    private static let parallelMinRowsPerBand = 256
    private static let maxParallelBands = 8

    /// Encodes a translucent canonical premultiplied sRGB RGBA8 raster directly as a color-type-6
    /// PNG (straight alpha per PNG spec, with RGB == 0 wherever alpha == 0 for RED-02), writing
    /// strictly allowlisted chunks (`IHDR`, `sRGB`, `IDAT`, `IEND`).
    /// If `Z_HUFFMAN_ONLY` (`.photographic`) produces a PNG larger than `maxHuffmanBytes` (default
    /// `ImportLimits.maxCompressedBytes`), retries with LZ77 (`.mixed`) so periodic images stay
    /// readable by `LibraryStore` and `ImageDecoder`.
    static func encodeTranslucentCanonical(
        _ image: CGImage, maxHuffmanBytes: Int = ImportLimits.maxCompressedBytes
    ) -> Data? {
        guard image.width > 0, image.height > 0,
            image.width <= 0x7FFF_FFFF, image.height <= 0x7FFF_FFFF,
            image.alphaInfo == .premultipliedLast,
            RenderRaster.isCanonicalSRGB(image)
        else { return nil }
        return unsafe RenderRaster.withCanonicalBytes(in: image) { ptr, rowBytes, totalBytes, _ -> Data? in
            let w = image.width, h = image.height
            let data = unsafe Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: totalBytes, deallocator: .none)
            let profile = PNGRowFilter.classify(data, width: w, height: h, bytesPerRow: rowBytes)
            guard let encoded = unsafe encodeRGBA32(ptr, width: w, height: h, profile: profile) else { return nil }
            if profile == .photographic, encoded.count > maxHuffmanBytes,
                let lz77 = unsafe encodeRGBA32(ptr, width: w, height: h, profile: .mixed),
                lz77.count < encoded.count
            {
                return lz77
            }
            return encoded
        } ?? nil
    }

    static func encodeOpaqueRGBX(
        _ bytes: Data, width: Int, height: Int, bytesPerRow: Int,
        maxHuffmanBytes: Int = ImportLimits.maxCompressedBytes
    ) -> Data? {
        let (rowBytes4, r4Overflow) = width.multipliedReportingOverflow(by: 4)
        let (pixelCount, pOverflow) = width.multipliedReportingOverflow(by: height)
        let (expectedBytes, eOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, width <= 0x7FFF_FFFF, height <= 0x7FFF_FFFF,
            !r4Overflow, !pOverflow, !eOverflow,
            bytesPerRow == rowBytes4, bytes.count == expectedBytes
        else { return nil }

        let profile = PNGRowFilter.classify(bytes, width: width, height: height, bytesPerRow: bytesPerRow)
        if profile == .interface, pixelCount >= minimumPalettePixels,
            let palette = tryPaletteEncode(bytes, width: width, height: height)
        {
            return palette
        }
        guard let encoded = encodeRGB24(bytes, width: width, height: height, profile: profile) else { return nil }
        if profile == .photographic, encoded.count > maxHuffmanBytes,
            let lz77 = encodeRGB24(bytes, width: width, height: height, profile: .mixed),
            lz77.count < encoded.count
        {
            return lz77
        }
        return encoded
    }

    /// Encodes as color-type-3 indexed PNG when the raster uses at most 256 distinct opaque colors.
    /// First checks cardinality with zero image-sized allocation, aborting on the 257th color.
    private static func tryPaletteEncode(_ rgba: Data, width: Int, height: Int) -> Data? {
        let rowBytes = width * 4
        var tableRGB = [UInt32](repeating: 0xFFFF_FFFF, count: 512)
        var tableIdx = [UInt8](repeating: 0, count: 512)
        var palette: [UInt8] = []
        palette.reserveCapacity(256 * 3)
        var colorCount = 0
        var overflowed = false

        unsafe rgba.withUnsafeBytes { src in
            tableRGB.withUnsafeMutableBufferPointer { tRGB in
                tableIdx.withUnsafeMutableBufferPointer { tIdx in
                    guard let rgbPtr = tRGB.baseAddress, let idxPtr = tIdx.baseAddress else { return }
                    var lastRGB: UInt32 = 0xFFFF_FFFF
                    guard let base = src.baseAddress else { return }
                    for row in Swift.stride(from: 0, to: src.count, by: rowBytes) {
                        if row > 0, unsafe memcmp(base + row, base + (row - rowBytes), rowBytes) == 0 { continue }
                        for offset in Swift.stride(from: row, to: row + rowBytes, by: 4) {
                            let rgb =
                                unsafe src.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian
                                & 0x00FF_FFFF
                            if rgb == lastRGB { continue }
                            lastRGB = rgb
                            var slot = Int(((rgb &* 0x9E37_79B1) >> 23) & 511)
                            while true {
                                let entry = unsafe rgbPtr[slot]
                                if entry == rgb { break }
                                if entry == 0xFFFF_FFFF {
                                    if colorCount == 256 {
                                        overflowed = true
                                        return
                                    }
                                    let idx = UInt8(colorCount)
                                    colorCount += 1
                                    unsafe rgbPtr[slot] = rgb
                                    unsafe idxPtr[slot] = idx
                                    palette.append(UInt8(rgb & 0xFF))
                                    palette.append(UInt8((rgb >> 8) & 0xFF))
                                    palette.append(UInt8((rgb >> 16) & 0xFF))
                                    break
                                }
                                slot = (slot + 1) & 511
                            }
                        }
                    }
                }
            }
        }
        guard !overflowed, colorCount > 0 else { return nil }

        let depth =
            switch colorCount {
            case 1...2: 1
            case 3...4: 2
            case 5...16: 4
            default: 8
            }
        let pitch = 1 + (width * depth + 7) / 8
        // The last row needs temporary space for unpacked indices before compaction in place.
        var strip = [UInt8](repeating: 0, count: (min(stripRows, height) - 1) * pitch + width + 1)

        return unsafe streamZlibPNG(
            width: width, height: height, colorType: 3, palette: palette, bitDepth: UInt8(depth), level: 6,
            strategy: Z_DEFAULT_STRATEGY,
            estimatedIDAT: min(4 * 1024 * 1024, pitch * height / 4),
            feed: { write in
                unsafe rgba.withUnsafeBytes { src -> Bool in
                    strip.withUnsafeMutableBufferPointer { dst -> Bool in
                        tableRGB.withUnsafeBufferPointer { tRGB -> Bool in
                            tableIdx.withUnsafeBufferPointer { tIdx -> Bool in
                                guard let dstBase = dst.baseAddress, let base = src.baseAddress,
                                    let rgbPtr = tRGB.baseAddress,
                                    let idxPtr = tIdx.baseAddress
                                else { return false }
                                var lastRGB: UInt32 = 0xFFFF_FFFF
                                var lastIdx: UInt8 = 0
                                var y0 = 0
                                while y0 < height {
                                    let y1 = min(y0 + stripRows, height)
                                    let rows = y1 - y0
                                    for r in 0..<rows {
                                        let rowOffset = (y0 + r) * width * 4
                                        let dstRow = unsafe dstBase + r * pitch
                                        if r > 0,
                                            unsafe memcmp(base + rowOffset, base + (rowOffset - rowBytes), rowBytes)
                                                == 0
                                        {
                                            unsafe memcpy(dstRow, dstRow - pitch, pitch)
                                            continue
                                        }
                                        unsafe dstRow[0] = 0
                                        for x in 0..<width {
                                            let rgb =
                                                unsafe src.loadUnaligned(
                                                    fromByteOffset: rowOffset + x * 4, as: UInt32.self
                                                )
                                                .littleEndian & 0x00FF_FFFF
                                            if rgb == lastRGB {
                                                unsafe dstRow[1 + x] = lastIdx
                                                continue
                                            }
                                            var slot = Int(((rgb &* 0x9E37_79B1) >> 23) & 511)
                                            while unsafe rgbPtr[slot] != rgb { slot = (slot + 1) & 511 }
                                            lastRGB = rgb
                                            lastIdx = unsafe idxPtr[slot]
                                            unsafe dstRow[1 + x] = lastIdx
                                        }
                                        if depth < 8 { unsafe pack(dstRow + 1, width: width, depth: depth) }
                                    }
                                    let flush = y1 == height ? Z_FINISH : Z_NO_FLUSH
                                    guard unsafe write(dstBase, rows * pitch, flush) else { return false }
                                    y0 = y1
                                }
                                return true
                            }
                        }
                    }
                }
            })
    }

    /// PNG places the leftmost sample in the high bits. Each row ends with zero padding.
    private static func pack(_ row: UnsafeMutablePointer<UInt8>, width: Int, depth: Int) {
        let perByte = 8 / depth
        for start in stride(from: 0, to: width, by: perByte) {
            var byte: UInt8 = 0
            for i in 0..<min(perByte, width - start) {
                byte |= unsafe row[start + i] << (8 - (i + 1) * depth)
            }
            unsafe row[start / perByte] = byte
        }
    }

    private static func encodeRGB24(_ rgba: Data, width: Int, height: Int, profile: PNGRowFilter.Profile) -> Data? {
        let (rowBytes3, r3Overflow) = width.multipliedReportingOverflow(by: 3)
        let dstStride = rowBytes3 + 1
        let maxStrip = min(stripRows, height)
        let (rgbStripBytes, rgbOverflow) = maxStrip.multipliedReportingOverflow(by: rowBytes3)
        let (filtStripBytes, filtOverflow) = maxStrip.multipliedReportingOverflow(by: dstStride)
        guard !r3Overflow, !rgbOverflow, !filtOverflow else { return nil }

        let useNone = profile == .interface
        let level: Int32 = profile == .photographic ? 1 : 3
        let strategy: Int32 =
            switch profile {
            case .interface: Z_DEFAULT_STRATEGY
            case .photographic: Z_HUFFMAN_ONLY
            case .mixed: Z_FILTERED
            }
        let bands = parallelBandCount(width: width, height: height)
        if bands > 1 {
            return unsafe rgba.withUnsafeBytes { srcRaw -> Data? in
                guard let srcBase = unsafe srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                return unsafe encodeParallelRGB24(
                    srcBase, width: width, height: height, rowBytes3: rowBytes3,
                    useNoneFilter: useNone, level: level, strategy: strategy, bands: bands)
            }
        }

        if useNone {
            let filtBase = UnsafeMutablePointer<UInt8>.allocate(capacity: filtStripBytes)
            defer { unsafe filtBase.deallocate() }
            return unsafe streamZlibPNG(
                width: width, height: height, colorType: 2, palette: nil, level: level, strategy: strategy,
                estimatedIDAT: max(256 * 1024, min(4 * 1024 * 1024, (width * height) / 4)),
                feed: { write in
                    unsafe rgba.withUnsafeBytes { srcRaw -> Bool in
                        guard let srcBase = srcRaw.baseAddress else { return false }
                        var y0 = 0
                        while y0 < height {
                            let y1 = min(y0 + stripRows, height)
                            let rows = y1 - y0
                            // Write RGB24 directly at stride `rowBytes3 + 1`, leaving byte 0 of each row for filter 0.
                            var src = unsafe vImage_Buffer(
                                data: UnsafeMutableRawPointer(mutating: srcBase + y0 * width * 4),
                                height: vImagePixelCount(rows), width: vImagePixelCount(width),
                                rowBytes: width * 4)
                            var dst = unsafe vImage_Buffer(
                                data: filtBase + 1, height: vImagePixelCount(rows),
                                width: vImagePixelCount(width), rowBytes: dstStride)
                            let err = unsafe vImageConvert_RGBA8888toRGB888(
                                &src, &dst, vImage_Flags(kvImageNoFlags))
                            guard err == kvImageNoError else { return false }
                            for r in 0..<rows {
                                unsafe filtBase[r * dstStride] = 0
                            }
                            let flush = y1 == height ? Z_FINISH : Z_NO_FLUSH
                            guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                            y0 = y1
                        }
                        return true
                    }
                })
        }

        let estimatedIDAT =
            profile == .photographic
            ? min(16 * 1024 * 1024, max(256 * 1024, width * height * 2))
            : max(256 * 1024, min(4 * 1024 * 1024, (width * height) / 2))
        let rgbBase = UnsafeMutablePointer<UInt8>.allocate(capacity: rgbStripBytes)
        defer { unsafe rgbBase.deallocate() }
        let filtBase = UnsafeMutablePointer<UInt8>.allocate(capacity: filtStripBytes)
        defer { unsafe filtBase.deallocate() }
        let prevBase = UnsafeMutablePointer<UInt8>.allocate(capacity: rowBytes3)
        defer { unsafe prevBase.deallocate() }

        return unsafe streamZlibPNG(
            width: width, height: height, colorType: 2, palette: nil, level: level, strategy: strategy,
            estimatedIDAT: estimatedIDAT,
            feed: { write in
                unsafe rgba.withUnsafeBytes { srcRaw -> Bool in
                    guard let srcBase = srcRaw.baseAddress else { return false }
                    var y0 = 0
                    while y0 < height {
                        let y1 = min(y0 + stripRows, height)
                        let rows = y1 - y0
                        var src = unsafe vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: srcBase + y0 * width * 4),
                            height: vImagePixelCount(rows), width: vImagePixelCount(width),
                            rowBytes: width * 4)
                        var dst = unsafe vImage_Buffer(
                            data: rgbBase, height: vImagePixelCount(rows),
                            width: vImagePixelCount(width), rowBytes: rowBytes3)
                        let err = unsafe vImageConvert_RGBA8888toRGB888(
                            &src, &dst, vImage_Flags(kvImageNoFlags))
                        guard err == kvImageNoError else { return false }

                        for r in 0..<rows {
                            let y = y0 + r
                            let sRow = unsafe rgbBase + r * rowBytes3
                            let dRow = unsafe filtBase + r * dstStride
                            unsafe dRow[0] = 2
                            if y == 0 {
                                _ = unsafe memcpy(dRow + 1, sRow, rowBytes3)
                            } else {
                                let pRow = unsafe (r == 0 ? prevBase : rgbBase + (r - 1) * rowBytes3)
                                unsafe writeUpFiltered(sRow, prev: pRow, dst: dRow + 1, count: rowBytes3)
                            }
                        }
                        if y1 < height {
                            _ = unsafe memcpy(prevBase, rgbBase + (rows - 1) * rowBytes3, rowBytes3)
                        }
                        let flush = y1 == height ? Z_FINISH : Z_NO_FLUSH
                        guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                        y0 = y1
                    }
                    return true
                }
            })
    }

    private static func parallelBandCount(width: Int, height: Int) -> Int {
        guard width * height >= parallelMinPixels, height >= parallelMinRowsPerBand * 2 else { return 1 }
        return min(maxParallelBands, height / parallelMinRowsPerBand)
    }

    @inline(__always)
    private static func writeUpFiltered(
        _ sRow: UnsafePointer<UInt8>, prev pRow: UnsafePointer<UInt8>,
        dst: UnsafeMutablePointer<UInt8>, count: Int
    ) {
        var x = 0
        while x + 32 <= count {
            let cur = unsafe UnsafeRawPointer(sRow + x).loadUnaligned(as: SIMD32<UInt8>.self)
            let up = unsafe UnsafeRawPointer(pRow + x).loadUnaligned(as: SIMD32<UInt8>.self)
            var diff = cur &- up
            withUnsafeBytes(of: &diff) { srcBytes in
                if let base = srcBytes.baseAddress { _ = unsafe memcpy(dst + x, base, 32) }
            }
            x &+= 32
        }
        while x + 16 <= count {
            let cur = unsafe UnsafeRawPointer(sRow + x).loadUnaligned(as: SIMD16<UInt8>.self)
            let up = unsafe UnsafeRawPointer(pRow + x).loadUnaligned(as: SIMD16<UInt8>.self)
            var diff = cur &- up
            withUnsafeBytes(of: &diff) { srcBytes in
                if let base = srcBytes.baseAddress { _ = unsafe memcpy(dst + x, base, 16) }
            }
            x &+= 16
        }
        while x < count {
            unsafe dst[x] = unsafe sRow[x] &- pRow[x]
            x &+= 1
        }
    }

    /// Converts premultiplied RGBA8 rows to PNG straight RGBA8 with RGB == 0 wherever alpha == 0.
    private static func unpremultiplyStrip(
        src: UnsafePointer<UInt8>, width: Int, rows: Int, into dst: UnsafeMutablePointer<UInt8>, dstStride: Int
    ) -> Bool {
        let srcRowBytes = width * 4
        var srcBuf = unsafe vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: src), height: vImagePixelCount(rows),
            width: vImagePixelCount(width), rowBytes: srcRowBytes)
        var dstBuf = unsafe vImage_Buffer(
            data: dst, height: vImagePixelCount(rows), width: vImagePixelCount(width), rowBytes: dstStride)
        let err = unsafe vImageUnpremultiplyData_RGBA8888(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
        guard err == kvImageNoError else { return false }
        // Guarantee RGB == 0 under alpha == 0 (RED-02).
        for r in 0..<rows {
            let row = unsafe dst + r * dstStride
            let raw = unsafe UnsafeMutableRawBufferPointer(start: row, count: srcRowBytes)
            let bothOpaqueMask: UInt64 = 0xFF00_0000_FF00_0000
            let lowAlphaMask: UInt64 = 0x0000_0000_FF00_0000
            let highAlphaMask: UInt64 = 0xFF00_0000_0000_0000
            let lowRGBMask: UInt64 = 0x0000_0000_00FF_FFFF
            let highRGBMask: UInt64 = 0x00FF_FFFF_0000_0000
            var i = 0
            while i + 8 <= srcRowBytes {
                let w = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                if (w & bothOpaqueMask) != bothOpaqueMask {
                    var c = w
                    if (c & lowAlphaMask) == 0 { c &= ~lowRGBMask }
                    if (c & highAlphaMask) == 0 { c &= ~highRGBMask }
                    if c != w { unsafe raw.storeBytes(of: c.littleEndian, toByteOffset: i, as: UInt64.self) }
                }
                i &+= 8
            }
            if i + 3 < srcRowBytes, unsafe raw[i + 3] == 0 {
                unsafe raw[i] = 0; unsafe raw[i + 1] = 0; unsafe raw[i + 2] = 0
            }
        }
        return true
    }

    private struct BandResult: @unchecked Sendable {
        var bytes: Data = Data()
        var rawByteCount: Int = 0
        var adler: UInt = 1
        var crc: UInt = 0
        var ok: Bool = false
    }

    /// Compresses `bands` horizontal slices in parallel using RFC 1951 raw deflate (`windowBits: -15`)
    /// joined with `Z_SYNC_FLUSH` (final band `Z_FINISH`) and exact `adler32_combine`/`crc32_combine`
    /// into one RFC 1950 zlib stream inside a single allowlisted `IDAT` chunk.
    private static func assembleParallelZlibPNG(
        width: Int, height: Int, colorType: UInt8, level: Int32, bands: Int,
        encodeBand: @Sendable (Int, Int, Int, Bool) -> BandResult
    ) -> Data? {
        let results = UnsafeMutablePointer<BandResult>.allocate(capacity: bands)
        unsafe results.initialize(repeating: BandResult(), count: bands)
        defer {
            unsafe results.deinitialize(count: bands)
            unsafe results.deallocate()
        }
        let nonisolatedResults = unsafe UncheckedSendablePointer(results)
        DispatchQueue.concurrentPerform(iterations: bands) { b in
            let yStart = (b * height) / bands
            let yEnd = ((b + 1) * height) / bands
            let isLast = b == bands - 1
            unsafe nonisolatedResults.pointer[b] = encodeBand(b, yStart, yEnd, isLast)
        }

        var totalCompressed = 2 + 4  // 2-byte zlib header + 4-byte Adler-32 trailer
        for b in 0..<bands {
            let r = unsafe results[b]
            guard r.ok, totalCompressed <= 0x7FFF_FFFF - r.bytes.count else { return nil }
            totalCompressed += r.bytes.count
        }

        var (png, idatLengthOffset, idatPayloadStart) = startPNGHeader(
            width: width, height: height, colorType: colorType, palette: nil, bitDepth: 8,
            estimatedIDAT: totalCompressed)
        // Standard zlib header (CM=8, CINFO=7 => 0x78) with matching FLEVEL and FCHECK (% 31 == 0).
        let zHeader: [UInt8] = level <= 1 ? [0x78, 0x01] : (level <= 5 ? [0x78, 0x5E] : [0x78, 0x9C])
        png.append(contentsOf: zHeader)

        let idatPrefix: [UInt8] = [0x49, 0x44, 0x41, 0x54, zHeader[0], zHeader[1]]
        var idatCRC: UInt = idatPrefix.withUnsafeBufferPointer { buf in
            unsafe crc32_z(0, buf.baseAddress, buf.count)
        }
        var combinedAdler: UInt = 1
        for b in 0..<bands {
            let r = unsafe results[b]
            png.append(r.bytes)
            combinedAdler = adler32_combine(combinedAdler, r.adler, r.rawByteCount)
            idatCRC = crc32_combine(idatCRC, r.crc, r.bytes.count)
        }
        let adler32Val = UInt32(truncatingIfNeeded: combinedAdler)
        let trailer: [UInt8] = [
            UInt8(truncatingIfNeeded: adler32Val >> 24),
            UInt8(truncatingIfNeeded: adler32Val >> 16),
            UInt8(truncatingIfNeeded: adler32Val >> 8),
            UInt8(truncatingIfNeeded: adler32Val),
        ]
        png.append(contentsOf: trailer)
        idatCRC = trailer.withUnsafeBufferPointer { buf in
            unsafe crc32_z(idatCRC, buf.baseAddress, buf.count)
        }
        return finishPNG(
            &png, idatLengthOffset: idatLengthOffset, idatPayloadStart: idatPayloadStart, idatCRC: idatCRC)
    }

    @unsafe private struct UncheckedSendablePointer<T>: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<T>
        init(_ pointer: UnsafeMutablePointer<T>) { unsafe self.pointer = pointer }
    }

    @unsafe private struct UncheckedSendableConstPointer<T>: @unchecked Sendable {
        let pointer: UnsafePointer<T>
        init(_ pointer: UnsafePointer<T>) { unsafe self.pointer = pointer }
    }

    /// Runs raw deflate (`windowBits: -15`) on one band's filtered scanlines, computing the band's
    /// Adler-32 over the filtered bytes and CRC-32 over the compressed output.
    private static func deflateRawBand(
        level: Int32, strategy: Int32, estimatedBytes: Int, isLast: Bool,
        feed: ((UnsafePointer<UInt8>, Int, Int32) -> Bool) -> Bool
    ) -> BandResult {
        var result = BandResult()
        result.bytes.reserveCapacity(max(4096, estimatedBytes))
        var stream = unsafe z_stream()
        let ok: Bool = withUnsafeMutablePointer(to: &stream) { strm in
            let initStatus = unsafe deflateInit2_(
                strm, level, Z_DEFLATED, -15, 8, strategy, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else { return false }
            defer { _ = unsafe deflateEnd(strm) }

            let chunkSize = 128 * 1024
            let dstBase = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { unsafe dstBase.deallocate() }
            return unsafe feed { input, count, flush in
                guard count <= Int(UInt32.max) else { return false }
                result.adler = unsafe adler32_z(result.adler, input, count)
                result.rawByteCount += count
                unsafe strm.pointee.next_in = UnsafeMutablePointer(mutating: input)
                unsafe strm.pointee.avail_in = UInt32(count)
                while true {
                    unsafe strm.pointee.next_out = dstBase
                    unsafe strm.pointee.avail_out = UInt32(chunkSize)
                    let status = unsafe deflate(strm, flush)
                    guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else { return false }
                    let produced = chunkSize - Int(unsafe strm.pointee.avail_out)
                    if produced > 0 {
                        unsafe result.bytes.append(dstBase, count: produced)
                        result.crc = unsafe crc32_z(result.crc, dstBase, produced)
                    }
                    if flush == Z_FINISH {
                        if status == Z_STREAM_END { return true }
                        if produced == 0 { return false }
                    } else if flush == Z_SYNC_FLUSH {
                        if unsafe (strm.pointee.avail_in == 0 && strm.pointee.avail_out > 0) { return true }
                    } else if unsafe (strm.pointee.avail_in == 0 && strm.pointee.avail_out > 0) {
                        return true
                    }
                }
            }
        }
        result.ok = ok && (!isLast || !result.bytes.isEmpty)
        return result
    }

    private static func encodeParallelRGB24(
        _ srcBase: UnsafePointer<UInt8>, width: Int, height: Int, rowBytes3: Int,
        useNoneFilter: Bool, level: Int32, strategy: Int32, bands: Int
    ) -> Data? {
        let srcRef = unsafe UncheckedSendableConstPointer(srcBase)
        let dstStride = rowBytes3 + 1
        return assembleParallelZlibPNG(
            width: width, height: height, colorType: 2, level: level, bands: bands
        ) { _, yStart, yEnd, isLast in
            let bandRows = yEnd - yStart
            let maxStrip = min(stripRows, bandRows)
            let est = max(16 * 1024, (width * bandRows) / (useNoneFilter ? 4 : 2))
            let endFlush = isLast ? Z_FINISH : Z_SYNC_FLUSH
            if useNoneFilter {
                let filtBase = UnsafeMutablePointer<UInt8>.allocate(capacity: maxStrip * dstStride)
                defer { unsafe filtBase.deallocate() }
                return unsafe deflateRawBand(level: level, strategy: strategy, estimatedBytes: est, isLast: isLast) {
                    write in
                    var y0 = yStart
                    while y0 < yEnd {
                        let y1 = min(y0 + stripRows, yEnd)
                        let rows = y1 - y0
                        var src = unsafe vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: srcRef.pointer + y0 * width * 4),
                            height: vImagePixelCount(rows), width: vImagePixelCount(width), rowBytes: width * 4)
                        var dst = unsafe vImage_Buffer(
                            data: filtBase + 1, height: vImagePixelCount(rows),
                            width: vImagePixelCount(width), rowBytes: dstStride)
                        guard
                            unsafe vImageConvert_RGBA8888toRGB888(&src, &dst, vImage_Flags(kvImageNoFlags))
                                == kvImageNoError
                        else { return false }
                        for r in 0..<rows { unsafe filtBase[r * dstStride] = 0 }
                        let flush = y1 == yEnd ? endFlush : Z_NO_FLUSH
                        guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                        y0 = y1
                    }
                    return true
                }
            }
            let rgbBase = UnsafeMutablePointer<UInt8>.allocate(capacity: maxStrip * rowBytes3)
            defer { unsafe rgbBase.deallocate() }
            let filtBase = UnsafeMutablePointer<UInt8>.allocate(capacity: maxStrip * dstStride)
            defer { unsafe filtBase.deallocate() }
            let prevBase = UnsafeMutablePointer<UInt8>.allocate(capacity: rowBytes3)
            defer { unsafe prevBase.deallocate() }
            if yStart > 0 {
                var pSrc = unsafe vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcRef.pointer + (yStart - 1) * width * 4),
                    height: 1, width: vImagePixelCount(width), rowBytes: width * 4)
                var pDst = unsafe vImage_Buffer(
                    data: prevBase, height: 1, width: vImagePixelCount(width), rowBytes: rowBytes3)
                guard
                    unsafe vImageConvert_RGBA8888toRGB888(&pSrc, &pDst, vImage_Flags(kvImageNoFlags)) == kvImageNoError
                else { return BandResult() }
            }
            return unsafe deflateRawBand(level: level, strategy: strategy, estimatedBytes: est, isLast: isLast) {
                write in
                var y0 = yStart
                while y0 < yEnd {
                    let y1 = min(y0 + stripRows, yEnd)
                    let rows = y1 - y0
                    var src = unsafe vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcRef.pointer + y0 * width * 4),
                        height: vImagePixelCount(rows), width: vImagePixelCount(width), rowBytes: width * 4)
                    var dst = unsafe vImage_Buffer(
                        data: rgbBase, height: vImagePixelCount(rows),
                        width: vImagePixelCount(width), rowBytes: rowBytes3)
                    guard
                        unsafe vImageConvert_RGBA8888toRGB888(&src, &dst, vImage_Flags(kvImageNoFlags))
                            == kvImageNoError
                    else { return false }
                    for r in 0..<rows {
                        let y = y0 + r
                        let sRow = unsafe rgbBase + r * rowBytes3
                        let dRow = unsafe filtBase + r * dstStride
                        unsafe dRow[0] = 2
                        if y == 0 {
                            _ = unsafe memcpy(dRow + 1, sRow, rowBytes3)
                        } else {
                            let pRow = unsafe (r == 0 ? prevBase : rgbBase + (r - 1) * rowBytes3)
                            unsafe writeUpFiltered(sRow, prev: pRow, dst: dRow + 1, count: rowBytes3)
                        }
                    }
                    if y1 < yEnd {
                        _ = unsafe memcpy(prevBase, rgbBase + (rows - 1) * rowBytes3, rowBytes3)
                    }
                    let flush = y1 == yEnd ? endFlush : Z_NO_FLUSH
                    guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                    y0 = y1
                }
                return true
            }
        }
    }

    private static func encodeRGBA32(
        _ srcBase: UnsafePointer<UInt8>, width: Int, height: Int, profile: PNGRowFilter.Profile
    ) -> Data? {
        let (rowBytes4, r4Overflow) = width.multipliedReportingOverflow(by: 4)
        let dstStride = rowBytes4 + 1
        let maxStrip = min(stripRows, height)
        guard !r4Overflow, !maxStrip.multipliedReportingOverflow(by: dstStride).overflow else { return nil }
        let useNone = profile == .interface
        let level: Int32 = profile == .photographic ? 1 : 3
        let strategy: Int32 =
            switch profile {
            case .interface: Z_DEFAULT_STRATEGY
            case .photographic: Z_HUFFMAN_ONLY
            case .mixed: Z_FILTERED
            }
        let bands = parallelBandCount(width: width, height: height)
        let srcRef = unsafe UncheckedSendableConstPointer(srcBase)
        if bands > 1 {
            return assembleParallelZlibPNG(
                width: width, height: height, colorType: 6, level: level, bands: bands
            ) { _, yStart, yEnd, isLast in
                let bandRows = yEnd - yStart
                let strip = min(stripRows, bandRows)
                let est = max(16 * 1024, (width * bandRows) / 3)
                let endFlush = isLast ? Z_FINISH : Z_SYNC_FLUSH
                if useNone {
                    let filtBase = UnsafeMutablePointer<UInt8>.allocate(capacity: strip * dstStride)
                    defer { unsafe filtBase.deallocate() }
                    return unsafe deflateRawBand(level: level, strategy: strategy, estimatedBytes: est, isLast: isLast)
                    {
                        write in
                        var y0 = yStart
                        while y0 < yEnd {
                            let y1 = min(y0 + stripRows, yEnd)
                            let rows = y1 - y0
                            guard
                                unsafe unpremultiplyStrip(
                                    src: srcRef.pointer + y0 * rowBytes4, width: width, rows: rows,
                                    into: filtBase + 1, dstStride: dstStride)
                            else { return false }
                            for r in 0..<rows { unsafe filtBase[r * dstStride] = 0 }
                            let flush = y1 == yEnd ? endFlush : Z_NO_FLUSH
                            guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                            y0 = y1
                        }
                        return true
                    }
                }
                let rgbaBase = UnsafeMutablePointer<UInt8>.allocate(capacity: strip * rowBytes4)
                defer { unsafe rgbaBase.deallocate() }
                let filtBase = UnsafeMutablePointer<UInt8>.allocate(capacity: strip * dstStride)
                defer { unsafe filtBase.deallocate() }
                let prevBase = UnsafeMutablePointer<UInt8>.allocate(capacity: rowBytes4)
                defer { unsafe prevBase.deallocate() }
                if yStart > 0 {
                    guard
                        unsafe unpremultiplyStrip(
                            src: srcRef.pointer + (yStart - 1) * rowBytes4, width: width, rows: 1,
                            into: prevBase, dstStride: rowBytes4)
                    else { return BandResult() }
                }
                return unsafe deflateRawBand(level: level, strategy: strategy, estimatedBytes: est, isLast: isLast) {
                    write in
                    var y0 = yStart
                    while y0 < yEnd {
                        let y1 = min(y0 + stripRows, yEnd)
                        let rows = y1 - y0
                        guard
                            unsafe unpremultiplyStrip(
                                src: srcRef.pointer + y0 * rowBytes4, width: width, rows: rows,
                                into: rgbaBase, dstStride: rowBytes4)
                        else { return false }
                        for r in 0..<rows {
                            let y = y0 + r
                            let sRow = unsafe rgbaBase + r * rowBytes4
                            let dRow = unsafe filtBase + r * dstStride
                            unsafe dRow[0] = 2
                            if y == 0 {
                                _ = unsafe memcpy(dRow + 1, sRow, rowBytes4)
                            } else {
                                let pRow = unsafe (r == 0 ? prevBase : rgbaBase + (r - 1) * rowBytes4)
                                unsafe writeUpFiltered(sRow, prev: pRow, dst: dRow + 1, count: rowBytes4)
                            }
                        }
                        if y1 < yEnd {
                            _ = unsafe memcpy(prevBase, rgbaBase + (rows - 1) * rowBytes4, rowBytes4)
                        }
                        let flush = y1 == yEnd ? endFlush : Z_NO_FLUSH
                        guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                        y0 = y1
                    }
                    return true
                }
            }
        }
        // Single-band streaming path for small translucent images.
        let filtBase = UnsafeMutablePointer<UInt8>.allocate(capacity: maxStrip * dstStride)
        defer { unsafe filtBase.deallocate() }
        if useNone {
            return unsafe streamZlibPNG(
                width: width, height: height, colorType: 6, palette: nil, level: level, strategy: strategy,
                estimatedIDAT: max(16 * 1024, (width * height) / 3),
                feed: { write in
                    var y0 = 0
                    while y0 < height {
                        let y1 = min(y0 + stripRows, height)
                        let rows = y1 - y0
                        guard
                            unsafe unpremultiplyStrip(
                                src: srcBase + y0 * rowBytes4, width: width, rows: rows,
                                into: filtBase + 1, dstStride: dstStride)
                        else { return false }
                        for r in 0..<rows { unsafe filtBase[r * dstStride] = 0 }
                        let flush = y1 == height ? Z_FINISH : Z_NO_FLUSH
                        guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                        y0 = y1
                    }
                    return true
                })
        }
        let rgbaBase = UnsafeMutablePointer<UInt8>.allocate(capacity: maxStrip * rowBytes4)
        defer { unsafe rgbaBase.deallocate() }
        let prevBase = UnsafeMutablePointer<UInt8>.allocate(capacity: rowBytes4)
        defer { unsafe prevBase.deallocate() }
        return unsafe streamZlibPNG(
            width: width, height: height, colorType: 6, palette: nil, level: level, strategy: strategy,
            estimatedIDAT: max(16 * 1024, (width * height) / 2),
            feed: { write in
                var y0 = 0
                while y0 < height {
                    let y1 = min(y0 + stripRows, height)
                    let rows = y1 - y0
                    guard
                        unsafe unpremultiplyStrip(
                            src: srcBase + y0 * rowBytes4, width: width, rows: rows,
                            into: rgbaBase, dstStride: rowBytes4)
                    else { return false }
                    for r in 0..<rows {
                        let y = y0 + r
                        let sRow = unsafe rgbaBase + r * rowBytes4
                        let dRow = unsafe filtBase + r * dstStride
                        unsafe dRow[0] = 2
                        if y == 0 {
                            _ = unsafe memcpy(dRow + 1, sRow, rowBytes4)
                        } else {
                            let pRow = unsafe (r == 0 ? prevBase : rgbaBase + (r - 1) * rowBytes4)
                            unsafe writeUpFiltered(sRow, prev: pRow, dst: dRow + 1, count: rowBytes4)
                        }
                    }
                    if y1 < height {
                        _ = unsafe memcpy(prevBase, rgbaBase + (rows - 1) * rowBytes4, rowBytes4)
                    }
                    let flush = y1 == height ? Z_FINISH : Z_NO_FLUSH
                    guard unsafe write(filtBase, rows * dstStride, flush) else { return false }
                    y0 = y1
                }
                return true
            })
    }

    private static func startPNGHeader(
        width: Int, height: Int, colorType: UInt8, palette: [UInt8]?, bitDepth: UInt8, estimatedIDAT: Int = 256 * 1024
    ) -> (png: Data, idatLengthOffset: Int, idatPayloadStart: Int) {
        let paletteBytes = palette.map { 12 + $0.count } ?? 0
        var png = Data(capacity: 8 + 25 + 13 + paletteBytes + 12 + estimatedIDAT + 12)
        png.append(contentsOf: DecodeFormat.pngSignature)
        var ihdr = Data(capacity: 13)
        appendBigEndian32(UInt32(width), to: &ihdr)
        appendBigEndian32(UInt32(height), to: &ihdr)
        ihdr.append(contentsOf: [bitDepth, colorType, 0, 0, 0])
        appendChunk("IHDR", payload: ihdr, to: &png)
        appendChunk("sRGB", payload: Data([0]), to: &png)
        if let palette { appendChunk("PLTE", payload: Data(palette), to: &png) }
        let idatLengthOffset = png.count
        png.append(contentsOf: [0, 0, 0, 0, 0x49, 0x44, 0x41, 0x54])
        return (png, idatLengthOffset, png.count)
    }

    private static func finishPNG(
        _ png: inout Data, idatLengthOffset: Int, idatPayloadStart: Int, idatCRC: UInt
    ) -> Data? {
        let idatCount = png.count - idatPayloadStart
        guard idatCount > 0, idatCount <= 0x7FFF_FFFF else { return nil }
        let len = UInt32(idatCount)
        png[idatLengthOffset] = UInt8(truncatingIfNeeded: len >> 24)
        png[idatLengthOffset + 1] = UInt8(truncatingIfNeeded: len >> 16)
        png[idatLengthOffset + 2] = UInt8(truncatingIfNeeded: len >> 8)
        png[idatLengthOffset + 3] = UInt8(truncatingIfNeeded: len)
        appendBigEndian32(UInt32(truncatingIfNeeded: idatCRC), to: &png)
        appendChunk("IEND", payload: Data(), to: &png)
        return png
    }

    /// Streams zlib deflate directly into the output PNG `Data`, updating `IDAT` CRC32 on the fly.
    private static func streamZlibPNG(
        width: Int, height: Int, colorType: UInt8, palette: [UInt8]?, bitDepth: UInt8 = 8, level: Int32,
        strategy: Int32,
        estimatedIDAT: Int = 256 * 1024,
        feed: ((UnsafePointer<UInt8>, Int, Int32) -> Bool) -> Bool
    ) -> Data? {
        var (png, idatLengthOffset, idatPayloadStart) = startPNGHeader(
            width: width, height: height, colorType: colorType, palette: palette, bitDepth: bitDepth,
            estimatedIDAT: estimatedIDAT)
        let idatTag: [UInt8] = [0x49, 0x44, 0x41, 0x54]
        var idatCRC: UInt = idatTag.withUnsafeBufferPointer { buf in
            unsafe crc32_z(0, buf.baseAddress, buf.count)
        }
        var stream = unsafe z_stream()
        let ok: Bool = withUnsafeMutablePointer(to: &stream) { strm in
            let initStatus = unsafe deflateInit2_(
                strm, level, Z_DEFLATED, 15, 8, strategy, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else { return false }
            defer { _ = unsafe deflateEnd(strm) }

            let chunkSize = 256 * 1024
            let dstBase = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { unsafe dstBase.deallocate() }
            return unsafe feed { input, count, flush in
                guard count <= Int(UInt32.max) else { return false }
                // `deflate` reads at most `avail_in` bytes from `next_in` without mutating it.
                unsafe strm.pointee.next_in = UnsafeMutablePointer(mutating: input)
                unsafe strm.pointee.avail_in = UInt32(count)
                while true {
                    unsafe strm.pointee.next_out = dstBase
                    unsafe strm.pointee.avail_out = UInt32(chunkSize)
                    let status = unsafe deflate(strm, flush)
                    guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else { return false }
                    let produced = chunkSize - Int(unsafe strm.pointee.avail_out)
                    if produced > 0 {
                        let idatCount = png.count - idatPayloadStart
                        guard idatCount <= 0x7FFF_FFFF - produced else { return false }
                        unsafe png.append(dstBase, count: produced)
                        idatCRC = unsafe crc32_z(idatCRC, dstBase, produced)
                    }
                    if flush == Z_FINISH {
                        if status == Z_STREAM_END { return true }
                        if produced == 0 { return false }
                    } else if unsafe (strm.pointee.avail_in == 0 && strm.pointee.avail_out > 0) {
                        return true
                    }
                }
            }
        }
        guard ok else { return nil }
        return finishPNG(
            &png, idatLengthOffset: idatLengthOffset, idatPayloadStart: idatPayloadStart, idatCRC: idatCRC)
    }

    private static func appendChunk(_ type: String, payload: Data, to output: inout Data) {
        let typeBytes = Array(type.utf8)
        appendBigEndian32(UInt32(payload.count), to: &output)
        output.append(contentsOf: typeBytes)
        output.append(payload)
        let crc = typeBytes.withUnsafeBufferPointer { t in
            var c = unsafe crc32_z(0, t.baseAddress, t.count)
            c = unsafe payload.withUnsafeBytes { p in
                unsafe crc32_z(c, p.baseAddress?.assumingMemoryBound(to: UInt8.self), p.count)
            }
            return UInt32(truncatingIfNeeded: c)
        }
        appendBigEndian32(crc, to: &output)
    }

    private static func appendBigEndian32(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value),
        ])
    }
}
