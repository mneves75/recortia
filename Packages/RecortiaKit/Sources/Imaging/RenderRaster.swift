import CoreGraphics
import Darwin
import Domain
import Foundation

/// The canonical working raster: sRGB, 8 bits per channel, premultiplied RGBA, tightly packed,
/// row 0 on top. Every render stage and the decoder write through this one type.
struct RenderRaster {
    static let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    static let colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.sRGB)

    private static let bothOpaqueMask: UInt64 = 0xFF00_0000_FF00_0000
    private static let lowAlphaMask: UInt64 = 0x0000_0000_FF00_0000
    private static let highAlphaMask: UInt64 = 0xFF00_0000_0000_0000
    private static let lowRGBMask: UInt64 = 0x0000_0000_00FF_FFFF
    private static let highRGBMask: UInt64 = 0x00FF_FFFF_0000_0000

    let width: Int
    let height: Int
    private(set) var bytes: Data

    var bounds: PixelRect { PixelRect(x: 0, y: 0, width: width, height: height) }
    var pixelCount: Int { width * height }

    /// `width × height × 4`, or nil for non-positive sides or overflow.
    static func byteCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let (area, areaOverflow) = width.multipliedReportingOverflow(by: height)
        let (total, totalOverflow) = area.multipliedReportingOverflow(by: 4)
        return areaOverflow || totalOverflow ? nil : total
    }

    static func isCanonicalSRGB(_ image: CGImage) -> Bool {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
            image.colorSpace?.name == CGColorSpace.sRGB
        else { return false }
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        guard order == .byteOrder32Big || order == .byteOrderDefault else { return false }
        let alpha = image.alphaInfo
        return alpha == .premultipliedLast || alpha == .noneSkipLast
    }

    /// Invokes `body` with tightly packed canonical RGBA8 bytes when `image` owns an uncropped backing buffer.
    static func withCanonicalBytes<R>(
        in image: CGImage,
        _ body: (_ bytes: UnsafePointer<UInt8>, _ rowBytes: Int, _ totalBytes: Int, _ isOpaqueAlpha: Bool) -> R
    ) -> R? {
        guard image.width > 0, image.height > 0, isCanonicalSRGB(image) else { return nil }
        let (rowBytes, rowOverflow) = image.width.multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = rowBytes.multipliedReportingOverflow(by: image.height)
        // Requiring `bytesPerRow == rowBytes` and exact `CFDataGetLength == totalBytes` proves
        // `image` is not a parent-backed `CGImage.cropping(to:)` subimage whose data provider starts
        // at the parent's (0, 0) instead of the crop origin.
        guard !rowOverflow, !totalOverflow, image.bytesPerRow == rowBytes,
            let cfData = image.dataProvider?.data,
            CFDataGetLength(cfData) == totalBytes,
            let ptr = unsafe CFDataGetBytePtr(cfData)
        else { return nil }
        let opaque = image.alphaInfo == .noneSkipLast
        return withExtendedLifetime(cfData) {
            unsafe body(ptr, rowBytes, totalBytes, opaque)
        }
    }

    /// True when `image` is already tightly packed canonical premultiplied sRGB RGBA8 and carries
    /// no non-zero RGB under alpha 0 (RED-02), so `renderBase` can return it without copying.
    static func isNormalizedCanonical(_ image: CGImage) -> Bool {
        guard image.width > 0, image.height > 0,
            image.bitsPerComponent == 8, image.bitsPerPixel == 32,
            image.colorSpace?.name == CGColorSpace.sRGB,
            image.alphaInfo == .premultipliedLast,
            let expectedBytes = byteCount(width: image.width, height: image.height),
            image.bytesPerRow == image.width * 4
        else { return false }
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        guard order == .byteOrder32Big || order == .byteOrderDefault else { return false }
        guard let cfData = image.dataProvider?.data, CFDataGetLength(cfData) == expectedBytes,
            let ptr = unsafe CFDataGetBytePtr(cfData)
        else { return false }
        // Invariant: `expectedBytes == CFDataGetLength(cfData)` and every offset stays in bounds.
        return withExtendedLifetime(cfData) {
            let raw = unsafe UnsafeRawBufferPointer(start: ptr, count: expectedBytes)
            var i = 0
            while i + 32 <= expectedBytes {
                let w0 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                let w1 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self))
                let w2 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self))
                let w3 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self))
                if ((w0 & w1 & w2 & w3) & bothOpaqueMask) != bothOpaqueMask {
                    if Self.hasUnnormalizedZeroAlpha(w0) || Self.hasUnnormalizedZeroAlpha(w1)
                        || Self.hasUnnormalizedZeroAlpha(w2) || Self.hasUnnormalizedZeroAlpha(w3)
                    {
                        return false
                    }
                }
                i += 32
            }
            while i + 8 <= expectedBytes {
                let w = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                if (w & bothOpaqueMask) != bothOpaqueMask, Self.hasUnnormalizedZeroAlpha(w) { return false }
                i += 8
            }
            if i + 4 <= expectedBytes {
                let a = unsafe raw[i + 3]
                if a == 0, unsafe (raw[i] | raw[i + 1] | raw[i + 2]) != 0 { return false }
            }
            return true
        }
    }

    @inline(__always)
    private static func hasUnnormalizedZeroAlpha(_ word: UInt64) -> Bool {
        ((word & lowAlphaMask) == 0 && (word & lowRGBMask) != 0)
            || ((word & highAlphaMask) == 0 && (word & highRGBMask) != 0)
    }

    init(width: Int, height: Int) throws(RenderError) {
        guard let count = Self.byteCount(width: width, height: height) else { throw RenderError.invalidGeometry }
        self.width = width
        self.height = height
        bytes = Data(count: count)
    }

    /// Allocates an uninitialized buffer; callers must overwrite every byte before exposing it.
    init(uninitializedWidth width: Int, height: Int) throws(RenderError) {
        guard let count = Self.byteCount(width: width, height: height) else { throw RenderError.invalidGeometry }
        guard let raw = unsafe malloc(count) else { throw RenderError.allocationFailed }
        self.width = width
        self.height = height
        bytes = unsafe Data(bytesNoCopy: raw, count: count, deallocator: .free)
    }

    /// An exact copy of `image` converted to the canonical format.
    init(image: CGImage) throws(RenderError) {
        if Self.isCanonicalSRGB(image) {
            try self.init(uninitializedWidth: image.width, height: image.height)
            if copyCanonicalPixels(from: image) { return }
            bytes.resetBytes(in: 0..<bytes.count)
        } else {
            try self.init(width: image.width, height: image.height)
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        try withContext { context in
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(image, in: rect)
        }
    }

    /// Copies canonical sRGB RGBA8 pixels directly when `image` fits inside this raster at `(dx, dy)`.
    /// Returns true on success; callers fall back to `CGContext.draw` when false.
    mutating func copyCanonicalPixels(from image: CGImage, toOffsetX dx: Int = 0, y dy: Int = 0) -> Bool {
        guard dx >= 0, dy >= 0, dx + image.width <= width, dy + image.height <= height else { return false }
        let dstRowBytes = width * 4
        return unsafe Self.withCanonicalBytes(in: image) { srcPtr, srcRowBytes, totalBytes, forceOpaque in
            let srcWidthBytes = srcRowBytes
            unsafe bytes.withUnsafeMutableBytes { dstBuffer in
                guard let dstBase = dstBuffer.baseAddress else { return }
                if dx == 0 && srcWidthBytes == dstRowBytes {
                    _ = unsafe memcpy(dstBase.advanced(by: dy * dstRowBytes), srcPtr, totalBytes)
                } else {
                    for row in 0..<image.height {
                        _ = unsafe memcpy(
                            dstBase.advanced(by: (dy + row) * dstRowBytes + dx * 4),
                            srcPtr.advanced(by: row * srcRowBytes), srcWidthBytes)
                    }
                }
                if forceOpaque {
                    for row in 0..<image.height {
                        let rowStart = (dy + row) * dstRowBytes + dx * 4
                        let rowEnd = rowStart + srcWidthBytes
                        var i = rowStart
                        while i + 8 <= rowEnd {
                            let word = UInt64(
                                littleEndian: unsafe dstBuffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                            unsafe dstBuffer.storeBytes(
                                of: (word | Self.bothOpaqueMask).littleEndian, toByteOffset: i, as: UInt64.self)
                            i += 8
                        }
                        if i + 3 < rowEnd { unsafe dstBuffer[i + 3] = 255 }
                    }
                }
            }
            return true
        } ?? false
    }

    /// Runs `body` with mutable access to the canonical RGBA8 pixel buffer.
    mutating func withMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) -> R) -> R {
        unsafe bytes.withUnsafeMutableBytes(body)
    }

    /// Runs `body` with a bitmap context over this raster (Core Graphics default: y up, pixel units).
    mutating func withContext(_ body: (CGContext) throws(RenderError) -> Void) throws(RenderError) {
        let (w, h) = (width, height)
        var created = false
        var failure: RenderError?
        unsafe bytes.withUnsafeMutableBytes { buffer in
            // Invariant: the context points into `bytes` storage and must not outlive this closure.
            guard let base = buffer.baseAddress, let space = Self.colorSpace,
                let context = unsafe CGContext(
                    data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                    bitmapInfo: Self.bitmapInfo)
            else { return }
            created = true
            do throws(RenderError) { try body(context) } catch { failure = error }
        }
        guard created else { throw RenderError.allocationFailed }
        if let failure { throw failure }
    }

    /// Like `withContext`, with a top-left origin and y growing downward.
    mutating func withTopLeftContext(_ body: (CGContext) throws(RenderError) -> Void) throws(RenderError) {
        let h = CGFloat(height)
        try withContext { (context: CGContext) throws(RenderError) in
            context.translateBy(x: 0, y: h)
            context.scaleBy(x: 1, y: -1)
            try body(context)
        }
    }

    /// Writes `color` into every pixel of `rect` (clipped to the raster). No blending, no
    /// antialiasing: an opaque color replaces the pixels exactly.
    mutating func fill(_ rect: PixelRect, with color: RGBA) {
        guard let clipped = rect.clipped(to: bounds) else { return }
        let a = Int(color.a)
        var pattern: (UInt8, UInt8, UInt8, UInt8) = (
            UInt8((Int(color.r) * a + 127) / 255),
            UInt8((Int(color.g) * a + 127) / 255),
            UInt8((Int(color.b) * a + 127) / 255),
            color.a
        )
        let rowBytes = width * 4
        let fillBytes = clipped.width * 4
        // Invariant: `clipped` lies within `bounds`, so every slice stays inside `buffer`.
        unsafe bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            withUnsafePointer(to: &pattern) { pat in
                if clipped.x == 0 && clipped.width == width {
                    unsafe memset_pattern4(base.advanced(by: clipped.y * rowBytes), pat, fillBytes * clipped.height)
                } else {
                    for y in clipped.y..<clipped.maxY {
                        unsafe memset_pattern4(base.advanced(by: y * rowBytes + clipped.x * 4), pat, fillBytes)
                    }
                }
            }
        }
    }

    /// Fully transparent pixels carry RGB 0, so no color survives under alpha 0 (RED-02).
    /// Returns true when every pixel has alpha 255.
    @discardableResult
    mutating func normalizeTransparentPixels() -> Bool {
        var opaque = true
        // Invariant: loop conditions keep every byte offset below `buffer.count`.
        unsafe bytes.withUnsafeMutableBytes { buffer in
            let count = buffer.count
            var i = 0
            while i + 32 <= count {
                let w0 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                let w1 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self))
                let w2 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self))
                let w3 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self))
                if ((w0 & w1 & w2 & w3) & Self.bothOpaqueMask) != Self.bothOpaqueMask {
                    opaque = false
                    unsafe Self.normalizeWord(w0, at: i, in: buffer)
                    unsafe Self.normalizeWord(w1, at: i + 8, in: buffer)
                    unsafe Self.normalizeWord(w2, at: i + 16, in: buffer)
                    unsafe Self.normalizeWord(w3, at: i + 24, in: buffer)
                }
                i += 32
            }
            while i + 8 <= count {
                let w = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                if (w & Self.bothOpaqueMask) != Self.bothOpaqueMask {
                    opaque = false
                    unsafe Self.normalizeWord(w, at: i, in: buffer)
                }
                i += 8
            }
            if i + 3 < count {
                let a = unsafe buffer[i + 3]
                if a != 255 {
                    opaque = false
                    if a == 0 {
                        unsafe buffer[i] = 0
                        unsafe buffer[i + 1] = 0
                        unsafe buffer[i + 2] = 0
                    }
                }
            }
        }
        return opaque
    }

    @inline(__always)
    private static func normalizeWord(_ word: UInt64, at offset: Int, in buffer: UnsafeMutableRawBufferPointer) {
        var cleaned = word
        if (cleaned & lowAlphaMask) == 0 { cleaned &= ~lowRGBMask }
        if (cleaned & highAlphaMask) == 0 { cleaned &= ~highRGBMask }
        if cleaned != word {
            unsafe buffer.storeBytes(of: cleaned.littleEndian, toByteOffset: offset, as: UInt64.self)
        }
    }

    /// Whether every pixel inside `rect` (clipped to `bounds`) has alpha 255.
    func isOpaque(in rect: PixelRect) -> Bool {
        guard let clipped = rect.clipped(to: bounds) else { return true }
        if clipped == bounds { return isOpaque }
        let rowBytes = width * 4
        let copyBytes = clipped.width * 4
        return unsafe bytes.withUnsafeBytes { buffer in
            for y in clipped.y..<clipped.maxY {
                var i = y * rowBytes + clipped.x * 4
                let end = i + copyBytes
                while i + 32 <= end {
                    let w0 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                    let w1 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self))
                    let w2 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self))
                    let w3 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self))
                    if ((w0 & w1 & w2 & w3) & Self.bothOpaqueMask) != Self.bothOpaqueMask { return false }
                    i += 32
                }
                while i + 8 <= end {
                    let w = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                    if (w & Self.bothOpaqueMask) != Self.bothOpaqueMask { return false }
                    i += 8
                }
                if i + 3 < end, unsafe buffer[i + 3] != 255 { return false }
            }
            return true
        }
    }

    /// Whether every pixel has alpha 255.
    var isOpaque: Bool {
        // Invariant: loop conditions keep every byte offset below `buffer.count`.
        unsafe bytes.withUnsafeBytes { buffer in
            let count = buffer.count
            var i = 0
            while i + 32 <= count {
                let w0 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                let w1 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self))
                let w2 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self))
                let w3 = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self))
                if ((w0 & w1 & w2 & w3) & Self.bothOpaqueMask) != Self.bothOpaqueMask { return false }
                i += 32
            }
            while i + 8 <= count {
                let w = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                if (w & Self.bothOpaqueMask) != Self.bothOpaqueMask { return false }
                i += 8
            }
            if i + 3 < count, unsafe buffer[i + 3] != 255 { return false }
            return true
        }
    }

    /// The smallest rectangle inside `rect` (clipped to the raster) holding every pixel with alpha
    /// 255; nil when there is none.
    func opaqueBounds(in rect: PixelRect) -> PixelRect? {
        guard let clipped = rect.clipped(to: bounds) else { return nil }
        let rowBytes = width * 4
        let xStart = clipped.x
        let xEnd = clipped.maxX
        var minY = -1
        var maxY = -1
        var minX = xEnd
        var maxX = xStart - 1
        // Invariant: `clipped` lies inside `bounds`, so every byte offset is below `buffer.count`.
        unsafe bytes.withUnsafeBytes { buffer in
            @inline(__always)
            func rowHasOpaque(_ y: Int) -> Bool {
                let base = y * rowBytes
                var offset = base + xStart * 4
                let limit = base + xEnd * 4
                while offset + 8 <= limit {
                    let w = UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                    if (w & Self.lowAlphaMask) == Self.lowAlphaMask || (w & Self.highAlphaMask) == Self.highAlphaMask {
                        return true
                    }
                    offset += 8
                }
                if offset + 3 < limit, unsafe buffer[offset + 3] == 255 { return true }
                return false
            }

            for y in clipped.y..<clipped.maxY where rowHasOpaque(y) {
                minY = y
                break
            }
            guard minY >= 0 else { return }
            for y in stride(from: clipped.maxY - 1, through: minY, by: -1) where rowHasOpaque(y) {
                maxY = y
                break
            }
            for y in minY...maxY {
                let rowAlpha = y * rowBytes + 3
                if minX > xStart {
                    var x = xStart
                    while x < minX {
                        if unsafe buffer[rowAlpha + x * 4] == 255 {
                            minX = x
                            break
                        }
                        x += 1
                    }
                }
                if maxX < xEnd - 1 {
                    var x = xEnd - 1
                    while x > maxX {
                        if unsafe buffer[rowAlpha + x * 4] == 255 {
                            maxX = x
                            break
                        }
                        x -= 1
                    }
                }
                if minX == xStart && maxX == xEnd - 1 { break }
            }
        }
        guard maxX >= xStart else { return nil }
        return PixelRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    /// Copies the pixels of `rect` clipped to the raster bounds, row-major; empty when they do
    /// not intersect. The copy is `clipped.width × clipped.height × 4` bytes.
    func pixels(in requested: PixelRect) -> [UInt8] {
        guard let rect = requested.clipped(to: bounds) else { return [] }
        let rowBytes = width * 4, outRow = rect.width * 4
        let total = outRow * rect.height
        return unsafe [UInt8](unsafeUninitializedCapacity: total) { dst, initializedCount in
            unsafe bytes.withUnsafeBytes { src in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                if rect.x == 0 && rect.width == width {
                    _ = unsafe memcpy(dstBase, srcBase.advanced(by: rect.y * rowBytes), total)
                } else {
                    for row in 0..<rect.height {
                        _ = unsafe memcpy(
                            dstBase.advanced(by: row * outRow),
                            srcBase.advanced(by: (rect.y + row) * rowBytes + rect.x * 4), outRow)
                    }
                }
            }
            initializedCount = total
        }
    }

    /// Writes `region` back, only inside `target`. Precondition: `region` holds every pixel of
    /// `regionRect`, packed row-major at `regionRect.width × 4` bytes per row; a shorter buffer traps.
    mutating func replace(_ target: PixelRect, from region: [UInt8], regionRect: PixelRect) {
        guard let clipped = target.clipped(to: bounds)?.clipped(to: regionRect) else { return }
        let rowBytes = width * 4, regionRow = regionRect.width * 4
        let length = clipped.width * 4
        precondition(region.count >= regionRect.height * regionRow)
        // Invariant: `clipped` lies inside both `bounds` and `regionRect`, and `region.count` was verified above.
        unsafe bytes.withUnsafeMutableBytes { dst in
            region.withUnsafeBytes { src in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                for y in clipped.y..<clipped.maxY {
                    let dstOffset = y * rowBytes + clipped.x * 4
                    let srcOffset = (y - regionRect.y) * regionRow + (clipped.x - regionRect.x) * 4
                    _ = unsafe memcpy(dstBase.advanced(by: dstOffset), srcBase.advanced(by: srcOffset), length)
                }
            }
        }
    }

    /// An immutable image sharing this raster's current bytes (copy-on-write protects it).
    func makeImage(opaque: Bool = false) -> CGImage? {
        guard let space = Self.colorSpace, let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        let alpha = opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
        // `decode: nil` passes no pointer.
        return unsafe CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: alpha | CGBitmapInfo.byteOrder32Big.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

extension PixelRect {
    func clipped(to other: PixelRect) -> PixelRect? {
        let x0 = Swift.max(x, other.x), y0 = Swift.max(y, other.y)
        let x1 = Swift.min(maxX, other.maxX), y1 = Swift.min(maxY, other.maxY)
        guard x1 > x0, y1 > y0 else { return nil }
        return PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// The smallest pixel rectangle covering `rect` (floor the minimum, ceil the maximum),
    /// clipped to `bounds`. Clamping happens in floating point, so huge values cannot trap.
    static func outward(_ rect: CGRect, within bounds: PixelRect) -> PixelRect? {
        guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
        let x0 = Swift.max(Double(bounds.x), Double(rect.minX).rounded(.down))
        let y0 = Swift.max(Double(bounds.y), Double(rect.minY).rounded(.down))
        let x1 = Swift.min(Double(bounds.maxX), Double(rect.maxX).rounded(.up))
        let y1 = Swift.min(Double(bounds.maxY), Double(rect.maxY).rounded(.up))
        guard x1 > x0, y1 > y0 else { return nil }
        return PixelRect(x: Int(x0), y: Int(y0), width: Int(x1 - x0), height: Int(y1 - y0))
    }
}
