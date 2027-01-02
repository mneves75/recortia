import Compression
import Domain
import Foundation

// Only pure checksum and byte-scan functions; no file or process APIs enter Imaging.
import func Darwin.memchr
import func zlib.adler32_z
import func zlib.crc32_z

/// Container formats accepted in v1 (FR-03).
/// The leading bytes that identify a PNG or JPEG file (FR-03): an import reads these first and
/// refuses anything else before reading the rest.
public enum ImageSignature {
    public static let length = 8

    public static func isSupported(_ head: Data) -> Bool { DecodeFormat.sniff(head) != nil }
}

/// The dimensions a PNG or JPEG declares, read from its container headers with the per-image
/// limits applied and before any pixel decode; the decoder later requires the decoded image to
/// have exactly this size.
public enum ImageHeader {
    public static func pixelSize(_ data: Data) throws(ImportError) -> PixelSize {
        switch DecodeFormat.sniff(data) {
        case .png: try DecodePNGStructure.layout(data).header.pixelSize
        case .jpeg: try DecodeJPEGStructure.header(data).pixelSize
        case nil: throw .unsupportedFormat
        }
    }

    /// Returns the display pixel size after applying EXIF orientation (swapping axes for
    /// orientations 5–8) through the same container validation path as `ImageDecoder.decode`.
    public static func canonicalPixelSize(_ data: Data) throws(ImportError) -> PixelSize {
        try ImageDecoder.canonicalPixelSize(data)
    }
}

enum DecodeFormat: Equatable {
    case png
    case jpeg

    var typeIdentifier: String {
        switch self {
        case .png: "public.png"
        case .jpeg: "public.jpeg"
        }
    }

    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Identifies the format from magic bytes alone.
    static func sniff(_ data: Data) -> DecodeFormat? {
        if data.count >= 8, data.prefix(8).elementsEqual(pngSignature) { return .png }
        if data.count >= 3, data.prefix(3).elementsEqual([0xFF, 0xD8, 0xFF]) { return .jpeg }
        return nil
    }
}

/// Dimensions and frame facts read from container headers, before any pixel decode.
struct DecodeHeader: Equatable {
    var pixelSize: PixelSize
    var isAnimated = false
}

/// Bounds-checked big-endian reads over `Data` with any start index.
struct DecodeByteReader {
    let data: Data

    var count: Int { data.count }

    func byte(_ offset: Int) -> UInt8 { data[data.startIndex + offset] }

    func uint16(_ offset: Int) -> Int { Int(byte(offset)) << 8 | Int(byte(offset + 1)) }

    func uint32(_ offset: Int) -> UInt32 {
        let idx = data.startIndex + offset
        return (UInt32(data[idx]) << 24) | (UInt32(data[idx &+ 1]) << 16)
            | (UInt32(data[idx &+ 2]) << 8) | UInt32(data[idx &+ 3])
    }

    func slice(_ range: Range<Int>) -> Data {
        data[(data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound)]
    }
}

/// CRC-32 as PNG uses it, from the system zlib's vectorized implementation.
enum DecodeCRC32 {
    static func checksum(_ bytes: Data) -> UInt32 {
        unsafe bytes.withUnsafeBytes { raw in
            // zlib reads exactly `raw.count` bytes of the buffer Data lends for this call; for an
            // empty buffer it reads nothing and returns the initial value, 0.
            let crc = unsafe crc32_z(0, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count)
            return UInt32(truncatingIfNeeded: crc)
        }
    }
}

/// PNG structure checks. ImageIO silently decodes damaged PNGs (bad CRCs, broken or truncated
/// deflate streams) into blank pixels, so the decoder validates the container itself.
enum DecodePNGStructure {
    struct Layout {
        var header: DecodeHeader
        var bitDepth: Int
        var colorType: Int
        var interlaced: Bool
        /// Payload ranges of the IDAT chunks, in order.
        var imageData: [Range<Int>]
        /// Whole-chunk ranges (length through CRC) that must never reach ImageIO.
        var withheldChunks: [Range<Int>] = []
        /// Byte offset immediately after the zero-length IEND chunk; any trailing bytes are truncated.
        var endOffset: Int = 0
        /// Payload range of a single valid `PLTE` chunk appearing before `IDAT`.
        var palettePayload: Range<Int>?
        /// True when any color-management, orientation, bit-depth, or transparency-override chunk
        /// prevents direct sRGB 8-bit decoding without ImageIO.
        var hasColorOrTransparencyOverride: Bool = false
    }

    /// `data` through IEND without the withheld chunks. Other chunks keep their bytes and CRCs, so
    /// ImageIO decodes exactly the IDAT stream `verifyImageData` checked and never sees trailing bytes.
    static func decodableBytes(_ data: Data, layout: Layout) -> Data {
        let limit = data.startIndex + layout.endOffset
        guard !layout.withheldChunks.isEmpty else {
            return layout.endOffset < data.count ? Data(data[data.startIndex..<limit]) : data
        }
        var output = Data(capacity: layout.endOffset)
        var cursor = data.startIndex
        for range in layout.withheldChunks {
            output.append(data[cursor..<(data.startIndex + range.lowerBound)])
            cursor = data.startIndex + range.upperBound
        }
        output.append(data[cursor..<limit])
        return output
    }

    private static let validDepths: [Int: Set<Int>] = [
        0: [1, 2, 4, 8, 16], 2: [8, 16], 3: [1, 2, 4, 8], 4: [8, 16], 6: [8, 16],
    ]
    private static let channels: [Int: Int] = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4]
    /// Real encoders split image data into chunks of 8 KiB or more, so even a 64 MiB file stays
    /// far below this; the cap stops millions of tiny chunks from multiplying the per-chunk work
    /// (CRC walk, range bookkeeping, the logical-byte lookup) of a single import.
    static let maxImageDataChunks = 65_536
    /// Non-IDAT chunks (excluding IHDR/IEND framing) are capped separately so `maxImageDataChunks`
    /// stays intact while hostile ancillary-chunk floods fail closed before ImageIO.
    static let maxNonImageDataChunks = 1_024
    /// Inflated `iCCP` profiles are bounded to 4 MiB before ImageIO ever parses them.
    static let maxICCProfileBytes = 4 * 1024 * 1024
    /// Ancillary chunks allowed to reach ImageIO for color, transparency, bit-depth, or orientation.
    /// Every other ancillary chunk (`zTXt`, `iTXt`, `tEXt`, `iDOT`, `pHYs`, `bKGD`, `tIME`, `sPLT`,
    /// etc.) is withheld so ImageIO cannot inflate untrusted compressed metadata.
    private static let tagIHDR: UInt32 = 0x4948_4452
    private static let tagPLTE: UInt32 = 0x504C_5445
    private static let tagIDAT: UInt32 = 0x4944_4154
    private static let tagIEND: UInt32 = 0x4945_4E44
    private static let tagSRGB: UInt32 = 0x7352_4742
    private static let tagEXIF: UInt32 = 0x6558_4966
    private static let tagICCP: UInt32 = 0x6943_4350
    private static let tagACTL: UInt32 = 0x6163_544C
    private static let tagFCTL: UInt32 = 0x6663_544C
    private static let tagFDAT: UInt32 = 0x6664_4154

    private static let allowedAncillaryTags: Set<UInt32> = [
        0x7452_4E53,  // tRNS
        0x7352_4742,  // sRGB
        0x6741_4D41,  // gAMA
        0x6348_524D,  // cHRM
        0x6349_4350,  // cICP
        0x6D44_4356,  // mDCV
        0x634C_4C49,  // cLLI
        0x7342_4954,  // sBIT
        0x6558_4966,  // eXIf
        0x6943_4350,  // iCCP
    ]

    private struct PNGParseState {
        var sawPalette = false
        var sawICCP = false
        var sawSRGB = false
        var sawEXIF = false
        var sawEnd = false
        var idatClosed = false
        var nonImageDataChunks = 0
    }

    /// Parses IHDR and enforces the dimension limits before walking the remaining chunks.
    static func layout(_ data: Data) throws(ImportError) -> Layout {
        let reader = DecodeByteReader(data: data)
        var layout = try parseIHDR(reader)
        var offset = 8 + 25
        var state = PNGParseState()
        while offset < reader.count {
            guard offset + 12 <= reader.count else { throw ImportError.corrupt }
            let length = Int(reader.uint32(offset))
            let (end, overflow) = (offset + 12).addingReportingOverflow(length)
            guard length <= 0x7FFF_FFFF, !overflow, end <= reader.count else { throw ImportError.corrupt }
            try verifyCRC(reader, chunkAt: offset, length: length)
            let tag = reader.uint32(offset + 4)
            if tag == tagIEND {
                guard length == 0 else { throw ImportError.corrupt }
                state.sawEnd = true
                layout.endOffset = end
                break  // bytes after IEND are truncated before ImageIO sees them
            }
            if tag == tagIDAT {
                guard !state.idatClosed, layout.imageData.count < maxImageDataChunks else { throw ImportError.corrupt }
                layout.imageData.append((offset + 8)..<(offset + 8 + length))
            } else {
                try consumeNonIDATChunk(
                    tag: tag, reader: reader, offset: offset, length: length, end: end,
                    layout: &layout, state: &state)
            }
            if !layout.imageData.isEmpty, tag != tagIDAT { state.idatClosed = true }
            offset = end
        }
        guard state.sawEnd, !layout.imageData.isEmpty, layout.colorType != 3 || state.sawPalette else {
            throw ImportError.corrupt
        }
        return layout
    }

    private static func parseIHDR(_ reader: DecodeByteReader) throws(ImportError) -> Layout {
        guard reader.count >= 8 + 25, reader.uint32(12) == tagIHDR,
            reader.uint32(8) == 13
        else { throw ImportError.corrupt }
        try verifyCRC(reader, chunkAt: 8, length: 13)
        let width = reader.uint32(16), height = reader.uint32(20)
        guard width > 0, height > 0, width <= 0x7FFF_FFFF, height <= 0x7FFF_FFFF else {
            throw ImportError.invalidDimensions
        }
        let size = PixelSize(width: Int(width), height: Int(height))
        try ImageDecoder.checkDimensions(size)

        let bitDepth = Int(reader.byte(24)), colorType = Int(reader.byte(25))
        guard validDepths[colorType]?.contains(bitDepth) == true, reader.byte(26) == 0, reader.byte(27) == 0,
            reader.byte(28) <= 1
        else { throw ImportError.corrupt }

        return Layout(
            header: DecodeHeader(pixelSize: size), bitDepth: bitDepth, colorType: colorType,
            interlaced: reader.byte(28) == 1, imageData: [])
    }

    private static func consumeNonIDATChunk(
        tag: UInt32, reader: DecodeByteReader, offset: Int, length: Int, end: Int,
        layout: inout Layout, state: inout PNGParseState
    ) throws(ImportError) {
        state.nonImageDataChunks += 1
        guard state.nonImageDataChunks <= maxNonImageDataChunks else { throw ImportError.corrupt }
        switch tag {
        case tagACTL, tagFCTL, tagFDAT:
            layout.header.isAnimated = true
            layout.withheldChunks.append(offset..<end)
        case tagPLTE:
            let maxEntries = layout.colorType == 3 ? (1 << layout.bitDepth) : 256
            guard !state.sawPalette, layout.imageData.isEmpty, length > 0, length % 3 == 0,
                length / 3 <= maxEntries,
                layout.colorType == 2 || layout.colorType == 3 || layout.colorType == 6
            else { throw ImportError.corrupt }
            layout.palettePayload = (offset + 8)..<(offset + 8 + length)
            state.sawPalette = true
        case tagIHDR:
            throw ImportError.corrupt
        case tagICCP:
            guard !state.sawICCP else { throw ImportError.corrupt }
            state.sawICCP = true
            layout.hasColorOrTransparencyOverride = true
            try verifyICCProfile(reader, payload: (offset + 8)..<(offset + 8 + length))
        case tagEXIF:
            // macOS/ImageIO PNGs routinely attach an `eXIf` chunk with Orientation == 1 (or no
            // orientation tag). Only non-identity orientations (2...8), duplicate `eXIf` chunks,
            // or malformed TIFF payloads require falling back to ImageIO.
            if !state.sawEXIF, Self.exifIsIdentityOrientation(reader, payload: (offset + 8)..<(offset + 8 + length)) {
                state.sawEXIF = true
            } else {
                state.sawEXIF = true
                layout.hasColorOrTransparencyOverride = true
            }
        default:
            if allowedAncillaryTags.contains(tag) {
                if tag == tagSRGB, !state.sawSRGB, layout.imageData.isEmpty, length == 1,
                    reader.byte(offset + 8) <= 3
                {
                    state.sawSRGB = true
                } else {
                    layout.hasColorOrTransparencyOverride = true
                }
            } else {
                // Unknown critical chunks (uppercase first byte, bit 5 == 0) must fail closed.
                guard reader.byte(offset + 4) & 0x20 != 0 else { throw ImportError.corrupt }
                layout.withheldChunks.append(offset..<end)
            }
        }
    }

    /// Parses TIFF IFD0 inside a PNG `eXIf` payload and returns true only when the TIFF header is
    /// well-formed and tag `0x0112` (Orientation) is absent or equals 1 (`.up`). Anything ambiguous,
    /// truncated, or rotated returns false so the caller falls back to ImageIO fail-closed.
    private static func exifIsIdentityOrientation(_ reader: DecodeByteReader, payload: Range<Int>) -> Bool {
        let count = payload.count
        guard count >= 8 else { return false }
        let base = payload.lowerBound
        let b0 = reader.byte(base), b1 = reader.byte(base + 1)
        let littleEndian: Bool
        if b0 == 0x49 && b1 == 0x49 {
            littleEndian = true
        } else if b0 == 0x4D && b1 == 0x4D {
            littleEndian = false
        } else {
            return false
        }
        @inline(__always)
        func u16(_ rel: Int) -> UInt16 {
            let lo = UInt16(reader.byte(base + rel))
            let hi = UInt16(reader.byte(base + rel + 1))
            return littleEndian ? (lo | (hi << 8)) : ((lo << 8) | hi)
        }
        @inline(__always)
        func u32(_ rel: Int) -> UInt32 {
            let a = UInt32(reader.byte(base + rel))
            let b = UInt32(reader.byte(base + rel + 1))
            let c = UInt32(reader.byte(base + rel + 2))
            let d = UInt32(reader.byte(base + rel + 3))
            return littleEndian ? (a | (b << 8) | (c << 16) | (d << 24)) : ((a << 24) | (b << 16) | (c << 8) | d)
        }
        guard u16(2) == 42 else { return false }
        let ifdOffset = Int(u32(4))
        guard ifdOffset >= 8, ifdOffset + 2 <= count else { return false }
        let entryCount = Int(u16(ifdOffset))
        // TIFF 6.0 §2 requires a 4-byte next-IFD offset immediately following the directory entries.
        guard entryCount <= 256, ifdOffset + 2 + entryCount * 12 + 4 <= count else { return false }
        var sawOrientation = false
        for idx in 0..<entryCount {
            let entry = ifdOffset + 2 + idx * 12
            let tag = u16(entry)
            if tag == 0x0112 {
                // Duplicate orientation tags are ambiguous -> fail closed to ImageIO.
                guard !sawOrientation else { return false }
                sawOrientation = true
                let fieldType = u16(entry + 2)
                let fieldCount = u32(entry + 4)
                guard fieldType == 3, fieldCount == 1 else { return false }
                let value = u16(entry + 8)
                guard value == 1 else { return false }
            }
        }
        return true
    }

    private static func verifyICCProfile(_ reader: DecodeByteReader, payload: Range<Int>) throws(ImportError) {
        var nameEnd = payload.lowerBound
        while nameEnd < payload.upperBound, reader.byte(nameEnd) != 0 {
            let b = reader.byte(nameEnd)
            guard (0x20...0x7E).contains(b) || b >= 0xA1 else { throw ImportError.corrupt }
            nameEnd += 1
        }
        let nameLength = nameEnd - payload.lowerBound
        guard (1...79).contains(nameLength), nameEnd + 2 <= payload.upperBound, reader.byte(nameEnd + 1) == 0 else {
            throw ImportError.corrupt
        }
        let produced = try verifyZlibStream(
            reader, ranges: [(nameEnd + 2)..<payload.upperBound], maxInflated: maxICCProfileBytes)
        guard produced > 0 else { throw ImportError.corrupt }
    }

    private static func verifyCRC(_ reader: DecodeByteReader, chunkAt offset: Int, length: Int) throws(ImportError) {
        let stored = reader.uint32(offset + 8 + length)
        let computed: UInt32 = unsafe reader.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            let ptr = unsafe base.advanced(by: offset + 4).assumingMemoryBound(to: UInt8.self)
            return UInt32(truncatingIfNeeded: unsafe crc32_z(0, ptr, length + 4))
        }
        guard computed == stored else { throw ImportError.corrupt }
    }

    /// Filtered scanline bytes the image data must inflate to (Adam7 passes when interlaced).
    static func expectedInflatedSize(_ layout: Layout) -> Int? {
        guard let channelCount = channels[layout.colorType] else { return nil }
        let bitsPerPixel = channelCount * layout.bitDepth
        let size = layout.header.pixelSize
        func passBytes(width: Int, height: Int) -> Int? {
            guard width > 0, height > 0 else { return 0 }
            let (bits, overflow) = width.multipliedReportingOverflow(by: bitsPerPixel)
            guard !overflow else { return nil }
            let (total, overflow2) = height.multipliedReportingOverflow(by: 1 + (bits + 7) / 8)
            return overflow2 ? nil : total
        }
        guard layout.interlaced else { return passBytes(width: size.width, height: size.height) }
        let passes = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
        var total = 0
        for (x0, y0, dx, dy) in passes {
            let w = size.width > x0 ? (size.width - x0 + dx - 1) / dx : 0
            let h = size.height > y0 ? (size.height - y0 + dy - 1) / dy : 0
            guard let bytes = passBytes(width: w, height: h) else { return nil }
            total += bytes
        }
        return total
    }

    private struct InflationLimit: Error {}

    /// Inflates the zlib stream in bounded pieces, checking its header, exact output size, and
    /// Adler-32 without holding the inflated data. A stream that inflates past the expected size
    /// (an inflation bomb) is abandoned as soon as it crosses the limit.
    static func verifyImageData(_ data: Data, layout: Layout) throws(ImportError) {
        guard let expected = expectedInflatedSize(layout) else { throw ImportError.invalidDimensions }
        let produced = try verifyZlibStream(
            DecodeByteReader(data: data), ranges: layout.imageData, maxInflated: expected)
        guard produced == expected else { throw ImportError.corrupt }
    }

    private static func verifyZlibStream(
        _ reader: DecodeByteReader, ranges: [Range<Int>], maxInflated: Int
    ) throws(ImportError) -> Int {
        let total = ranges.reduce(0) { $0 + $1.count }
        guard total >= 6 else { throw ImportError.corrupt }

        func logicalByte(_ index: Int) -> UInt8 {
            var remaining = index
            for range in ranges {
                if remaining < range.count { return reader.byte(range.lowerBound + remaining) }
                remaining -= range.count
            }
            return 0
        }
        let cmf = Int(logicalByte(0)), flg = Int(logicalByte(1))
        guard cmf & 0x0F == 8, cmf >> 4 <= 7, (cmf << 8 | flg) % 31 == 0, flg & 0x20 == 0 else {
            throw ImportError.corrupt
        }
        let storedAdler = (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(logicalByte(total - 4 + $1)) }

        var produced = 0
        var adler: UInt = 1
        do {
            let filter = try OutputFilter(.decompress, using: .zlib, bufferCapacity: 64 * 1024) { chunk in
                guard let chunk, !chunk.isEmpty else { return }
                produced += chunk.count
                if produced > maxInflated { throw InflationLimit() }
                adler = unsafe chunk.withUnsafeBytes { raw in
                    // Non-empty, so the base address exists; zlib reads exactly `raw.count` bytes
                    // of the buffer Data lends for this call. (A nil buffer would reset the sum.)
                    unsafe adler32_z(adler, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count)
                }
            }
            // Feed the raw DEFLATE body: skip the 2-byte zlib header, hold back the Adler-32 trailer.
            var logical = 0
            let bodyEnd = total - 4
            for range in ranges {
                let start = max(logical, 2), end = min(logical + range.count, bodyEnd)
                var cursor = start
                while cursor < end {
                    let next = min(end, cursor + 64 * 1024)
                    let local = (range.lowerBound + cursor - logical)..<(range.lowerBound + next - logical)
                    try filter.write(reader.slice(local))
                    cursor = next
                }
                logical += range.count
            }
            try filter.finalize()
        } catch {
            throw ImportError.corrupt
        }
        guard UInt32(truncatingIfNeeded: adler) == storedAdler else { throw ImportError.corrupt }
        return produced
    }
}

/// JPEG header parsing: dimensions come from the single SOFn segment, before any decode. The walk
/// continues through every scan so a second frame header (which decoders resolve differently)
/// is rejected.
enum DecodeJPEGStructure {
    /// Progressive encoders write about 10 scans; the cap bounds decode work for crafted files.
    static let maxScans = 128

    /// Walks every marker segment to EOI (skipping each scan's entropy-coded data), so dimensions
    /// come from the only frame header: a second SOFn anywhere, a scan before any frame, or more
    /// than `maxScans` scans is corrupt. A file that ends inside its last scan (no EOI) is accepted
    /// if it had a frame and a scan, as decoders do.
    static func header(_ data: Data) throws(ImportError) -> DecodeHeader {
        let reader = DecodeByteReader(data: data)
        var offset = 2
        var frame: DecodeHeader?
        var scans = 0
        while offset + 2 <= reader.count {
            guard reader.byte(offset) == 0xFF else { throw ImportError.corrupt }
            let marker = reader.byte(offset + 1)
            if marker == 0xFF {
                offset += 1
                continue
            }
            if marker == 0xD9 { break }
            if (0xD0...0xD7).contains(marker) || marker == 0x01 {
                offset += 2
                continue
            }
            guard offset + 4 <= reader.count else { throw ImportError.corrupt }
            let length = reader.uint16(offset + 2)
            guard length >= 2, offset + 2 + length <= reader.count else { throw ImportError.corrupt }
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                guard length >= 8, frame == nil else { throw ImportError.corrupt }
                let height = reader.uint16(offset + 5), width = reader.uint16(offset + 7)
                guard width > 0, height > 0 else { throw ImportError.invalidDimensions }
                let size = PixelSize(width: width, height: height)
                try ImageDecoder.checkDimensions(size)
                frame = DecodeHeader(pixelSize: size)
            }
            offset += 2 + length
            if marker == 0xDA {
                scans += 1
                guard frame != nil, scans <= maxScans else { throw ImportError.corrupt }
                offset = nextMarker(reader, after: offset)
            }
        }
        guard let frame, scans > 0 else { throw ImportError.corrupt }
        return frame
    }

    /// The offset of the first marker after entropy-coded data starting at `start`: an 0xFF not
    /// followed by a stuffed 0x00 or a restart marker. `reader.count` when the data ends first.
    private static func nextMarker(_ reader: DecodeByteReader, after start: Int) -> Int {
        let count = reader.count
        guard start + 1 < count else { return count }
        return unsafe reader.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return count }
            var index = start
            // Invariant: `index + 1 < count`, so `base + index` lies within `raw`, `memchr` stops
            // at `count - 1`, and `hit + 1 < count` holds for every match.
            while index + 1 < count {
                guard let found = unsafe memchr(base + index, 0xFF, count - 1 - index) else { return count }
                let hit = unsafe base.distance(to: found)
                let next = unsafe raw[hit + 1]
                if next != 0x00, next != 0xFF, !(0xD0...0xD7).contains(next) { return hit }
                index = hit + (next == 0xFF ? 1 : 2)
            }
            return count
        }
    }
}
