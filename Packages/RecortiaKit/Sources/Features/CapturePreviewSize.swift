import CoreGraphics

/// How large Quick Actions shows a capture, in points.
public enum CapturePreviewSize {
    public static let thumbnailBounds = CGSize(width: 240, height: 160)

    public static func thumbnail(of image: CGSize) -> CGSize {
        scaled(image, by: min(thumbnailBounds.width / image.width, thumbnailBounds.height / image.height))
    }

    /// Pixel for pixel, or twice the thumbnail where that is larger, and always whole in `room`.
    public static func expanded(of image: CGSize, backingScale: CGFloat, in room: CGSize) -> CGSize {
        let preferred = max(1 / backingScale, 2 * thumbnail(of: image).width / image.width)
        return scaled(image, by: min(preferred, room.width / image.width, room.height / image.height))
    }

    private static func scaled(_ image: CGSize, by scale: CGFloat) -> CGSize {
        CGSize(width: image.width * scale, height: image.height * scale)
    }
}
