import Accelerate.vImage
import CoreGraphics
import Domain
import Foundation
import ImageIO

/// Bounded PNG/JPEG import (FR-03, IO-01). Order of checks: byte count, magic bytes, container
/// structure and declared dimensions, frame count, then a single full decode. The output is the
/// canonical format with EXIF orientation applied exactly once. Decoding never touches the
/// network and never writes to the input.
public enum ImageDecoder {
    private struct ValidatedImageSource {
        let source: CGImageSource
        let width: Int
        let height: Int
        let orientation: DecodeOrientation

        var canonicalSize: PixelSize {
            orientation.swapsAxes ? PixelSize(width: height, height: width) : PixelSize(width: width, height: height)
        }
    }

    private static func prepareImageSource(
        _ decodable: Data, format: DecodeFormat, header: DecodeHeader
    ) throws(ImportError) -> ValidatedImageSource {
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(decodable as CFData, noCache) else { throw ImportError.corrupt }
        guard (CGImageSourceGetType(source) as String?) == format.typeIdentifier else {
            throw ImportError.unsupportedFormat
        }
        guard CGImageSourceGetCount(source) == 1 else { throw ImportError.multiFrame }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, noCache) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            PixelSize(width: width, height: height) == header.pixelSize
        else { throw ImportError.corrupt }
        let orientation = (properties[kCGImagePropertyOrientation] as? Int).flatMap(DecodeOrientation.init) ?? .up
        return ValidatedImageSource(source: source, width: width, height: height, orientation: orientation)
    }

    static func canonicalPixelSize(_ data: Data) throws(ImportError) -> PixelSize {
        if ImportLimits.check(byteCount: data.count) != nil { throw ImportError.tooManyBytes }
        guard let format = DecodeFormat.sniff(data) else { throw ImportError.unsupportedFormat }
        let header: DecodeHeader
        let decodable: Data
        switch format {
        case .png:
            let layout = try DecodePNGStructure.layout(data)
            if layout.header.isAnimated { throw ImportError.multiFrame }
            if !layout.hasColorOrTransparencyOverride {
                return layout.header.pixelSize
            }
            header = layout.header
            decodable = DecodePNGStructure.decodableBytes(data, layout: layout)
        case .jpeg:
            header = try DecodeJPEGStructure.header(data)
            decodable = data
        }
        return try prepareImageSource(decodable, format: format, header: header).canonicalSize
    }

    public static func decode(_ data: Data) throws(ImportError) -> DecodedImage {
        if ImportLimits.check(byteCount: data.count) != nil { throw ImportError.tooManyBytes }
        guard let format = DecodeFormat.sniff(data) else { throw ImportError.unsupportedFormat }

        let header: DecodeHeader
        let decodable: Data
        switch format {
        case .png:
            let layout = try DecodePNGStructure.layout(data)
            if layout.header.isAnimated { throw ImportError.multiFrame }
            if let direct = try DecodePNGDirect.decodeIfEligible(data, layout: layout) {
                return direct
            }
            try DecodePNGStructure.verifyImageData(data, layout: layout)
            header = layout.header
            decodable = DecodePNGStructure.decodableBytes(data, layout: layout)
        case .jpeg:
            header = try DecodeJPEGStructure.header(data)
            decodable = data
        }

        let validated = try prepareImageSource(decodable, format: format, header: header)
        let decodeOptions =
            [kCGImageSourceShouldCache: false, kCGImageSourceShouldCacheImmediately: false] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(validated.source, 0, decodeOptions),
            image.width == validated.width, image.height == validated.height
        else { throw ImportError.corrupt }
        return try canonical(image, orientation: validated.orientation)
    }

    /// Decodes a bounded thumbnail directly without allocating the full-resolution RGBA buffer.
    /// Enforces identical magic-byte, container-structure, `iCCP`, chunk-allowlist, animation,
    /// inflation-bomb, and `ImportLimits` checks as `decode(_:)`.
    public static func decodeThumbnail(_ data: Data, maxPixelSize: Int) throws(ImportError) -> DecodedImage {
        guard maxPixelSize > 0 else { throw ImportError.invalidDimensions }
        if ImportLimits.check(byteCount: data.count) != nil { throw ImportError.tooManyBytes }
        guard let format = DecodeFormat.sniff(data) else { throw ImportError.unsupportedFormat }

        let header: DecodeHeader
        let decodable: Data
        switch format {
        case .png:
            let layout = try DecodePNGStructure.layout(data)
            if layout.header.isAnimated { throw ImportError.multiFrame }
            if let direct = try DecodePNGDirect.decodeThumbnailIfEligible(
                data, layout: layout, maxPixelSize: maxPixelSize)
            {
                return direct
            }
            try DecodePNGStructure.verifyImageData(data, layout: layout)
            header = layout.header
            decodable = DecodePNGStructure.decodableBytes(data, layout: layout)
        case .jpeg:
            header = try DecodeJPEGStructure.header(data)
            decodable = data
        }

        let validated = try prepareImageSource(decodable, format: format, header: header)
        if max(validated.width, validated.height) <= maxPixelSize {
            let decodeOptions =
                [kCGImageSourceShouldCache: false, kCGImageSourceShouldCacheImmediately: false] as CFDictionary
            guard let image = CGImageSourceCreateImageAtIndex(validated.source, 0, decodeOptions),
                image.width == validated.width, image.height == validated.height
            else { throw ImportError.corrupt }
            return try canonical(image, orientation: validated.orientation)
        }

        let thumbOptions =
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
            ] as CFDictionary
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(validated.source, 0, thumbOptions),
            thumb.width > 0, thumb.height > 0, thumb.width <= maxPixelSize, thumb.height <= maxPixelSize
        else { throw ImportError.corrupt }
        return try canonical(thumb, orientation: .up)
    }

    /// Converts a capture (or any in-memory image) to the canonical format after the same limits.
    public static func canonicalize(_ image: CGImage) throws(ImportError) -> DecodedImage {
        try checkDimensions(PixelSize(width: image.width, height: image.height))
        return try canonical(image, orientation: .up)
    }

    /// The pre-decode limit check: positive sides, no overflow in the RGBA row/area arithmetic,
    /// and at most `ImportLimits.maxPixelArea` pixels.
    package static func checkDimensions(_ size: PixelSize) throws(ImportError) {
        switch ImportLimits.check(pixelSize: size) {
        case .tooManyPixels: throw ImportError.tooManyPixels
        case .invalidDimensions, .tooManyBytes: throw ImportError.invalidDimensions
        case nil: break
        }
        guard RenderRaster.byteCount(width: size.width, height: size.height) != nil else {
            throw ImportError.invalidDimensions
        }
    }

    private static func canonical(_ image: CGImage, orientation: DecodeOrientation) throws(ImportError) -> DecodedImage
    {
        if orientation == .up, let fast = try fastCanonical(image) { return fast }
        let w = image.width, h = image.height
        let swapsAxes = orientation.swapsAxes
        let outputWidth = swapsAxes ? h : w, outputHeight = swapsAxes ? w : h
        var raster: RenderRaster
        do {
            raster = try RenderRaster(width: outputWidth, height: outputHeight)
            try raster.withTopLeftContext { context in
                context.setBlendMode(.copy)
                context.interpolationQuality = .none
                context.concatenate(orientation.transform(width: Double(w), height: Double(h)))
                // Draw upright in the stored image's own top-left pixel space.
                context.translateBy(x: 0, y: CGFloat(h))
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        } catch {
            throw ImportError.corrupt
        }
        guard let canonicalImage = raster.makeImage() else { throw ImportError.corrupt }
        return DecodedImage(image: canonicalImage)
    }

    /// Zero-copy / vectorized canonicalization for tightly packed 8-bpc sRGB 32-bpp images.
    /// Requiring `bytesPerRow == width * 4` and `sourceBytes.count == width * height * 4` proves
    /// the image is not a proper `CGImage.cropping(to:)` sub-crop (which keeps its parent's
    /// full buffer and stride), so `dataProvider.data` always begins at pixel (0, 0) and owns no
    /// uncropped parent backing.
    private static func fastCanonical(_ image: CGImage) throws(ImportError) -> DecodedImage? {
        let w = image.width, h = image.height
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.bytesPerRow == w * 4,
            unsafe image.decode == nil,
            let expectedBytes = RenderRaster.byteCount(width: w, height: h),
            let space = RenderRaster.colorSpace, image.colorSpace == space
        else { return nil }

        let alpha = image.alphaInfo
        let order = image.byteOrderInfo
        let isCanonicalRGBA = alpha == .premultipliedLast && order == .order32Big
        let isBGRA = alpha == .premultipliedFirst && order == .order32Little
        let isBGRX = alpha == .noneSkipFirst && order == .order32Little
        let isRGBX = alpha == .noneSkipLast && order == .order32Big
        guard isCanonicalRGBA || isBGRA || isBGRX || isRGBX else { return nil }

        guard let sourceBytes = image.dataProvider?.data as Data?, sourceBytes.count == expectedBytes else {
            return nil
        }
        if isCanonicalRGBA {
            return makeCanonicalImage(bytes: sourceBytes, width: w, height: h, space: space)
        }
        let converted = permuteToCanonicalRGBA(
            sourceBytes, width: w, height: h, swapRedBlue: isBGRA || isBGRX, forceOpaque: isBGRX || isRGBX)
        guard let converted else { return nil }
        return makeCanonicalImage(bytes: converted, width: w, height: h, space: space)
    }

    private static func makeCanonicalImage(bytes: Data, width: Int, height: Int, space: CGColorSpace) -> DecodedImage? {
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        // `decode: nil` passes no pointer.
        guard
            let image = unsafe CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: RenderRaster.bitmapInfo), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return DecodedImage(image: image)
    }

    private static func permuteToCanonicalRGBA(
        _ source: Data, width: Int, height: Int, swapRedBlue: Bool, forceOpaque: Bool
    ) -> Data? {
        let rowBytes = width * 4
        let byteCount = source.count
        guard let raw = unsafe malloc(max(1, byteCount)) else { return nil }
        var output = unsafe Data(bytesNoCopy: raw, count: byteCount, deallocator: .free)
        if swapRedBlue && forceOpaque {
            unsafe source.withUnsafeBytes { srcRaw in
                unsafe output.withUnsafeMutableBytes { dstRaw in
                    guard let dstBase = dstRaw.baseAddress else { return }
                    let lowMask = SIMD4<UInt32>(repeating: 0x0000_00FF)
                    let greenMask = SIMD4<UInt32>(repeating: 0x0000_FF00)
                    let alphaMask = SIMD4<UInt32>(repeating: 0xFF00_0000)
                    var i = 0
                    while i + 16 <= byteCount {
                        let px = unsafe srcRaw.loadUnaligned(fromByteOffset: i, as: SIMD4<UInt32>.self)
                        let swapped = (px & greenMask) | ((px & lowMask) &<< 16) | ((px &>> 16) & lowMask) | alphaMask
                        withUnsafeBytes(of: swapped) {
                            unsafe dstBase.advanced(by: i).copyMemory(from: $0.baseAddress!, byteCount: 16)
                        }
                        i &+= 16
                    }
                    while i + 4 <= byteCount {
                        let px = UInt32(littleEndian: unsafe srcRaw.loadUnaligned(fromByteOffset: i, as: UInt32.self))
                        let swapped = (px & 0x0000_FF00) | ((px & 0xFF) &<< 16) | ((px &>> 16) & 0xFF) | 0xFF00_0000
                        unsafe dstRaw.storeBytes(of: swapped.littleEndian, toByteOffset: i, as: UInt32.self)
                        i &+= 4
                    }
                }
            }
            return output
        }
        let status: vImage_Error = unsafe source.withUnsafeBytes { srcRaw in
            unsafe output.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else {
                    return kvImageNullPointerArgument
                }
                // `vImage` reads `srcBuf` without mutating it; both buffers have exact size
                // `height * rowBytes` checked by `fastCanonical`.
                var srcBuf = unsafe vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase), height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: rowBytes)
                var dstBuf = unsafe vImage_Buffer(
                    data: dstBase, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
                let flags = vImage_Flags(kvImageNoFlags)
                if swapRedBlue {
                    let map: [UInt8] = [2, 1, 0, 3]
                    return unsafe vImagePermuteChannels_ARGB8888(&srcBuf, &dstBuf, map, flags)
                }
                return unsafe vImageOverwriteChannelsWithScalar_ARGB8888(255, &srcBuf, &dstBuf, 0x1, flags)
            }
        }
        return status == kvImageNoError ? output : nil
    }
}

/// EXIF/TIFF orientation values 1–8.
enum DecodeOrientation: Int {
    case up = 1, upMirrored, down, downMirrored, leftMirrored, right, rightMirrored, left

    var swapsAxes: Bool { rawValue >= 5 }

    /// Maps stored top-left pixel coordinates to display coordinates (both y-down).
    func transform(width w: Double, height h: Double) -> CGAffineTransform {
        switch self {
        case .up: CGAffineTransform.identity
        case .upMirrored: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case .down: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case .downMirrored: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case .leftMirrored: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .right: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        case .rightMirrored: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case .left: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        }
    }
}
