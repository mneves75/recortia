import CoreGraphics
import Foundation
import Imaging

/// macOS compiles its text recognition models at the first read after a while, which took 98 s on a
/// Mac where the next read took 0.3 s. A test that measures the app reads once before it starts.
func warmUpVision(_ image: CGImage) async {
    _ = try? await TextRecognizer().recognize(image, languages: [Locale.Language(identifier: "en-US")])
}
