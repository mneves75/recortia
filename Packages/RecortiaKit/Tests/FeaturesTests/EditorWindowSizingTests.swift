import Domain
import Testing

@testable import Features

@Suite("Editor window size (FR-04)")
struct EditorWindowSizingTests {
    // The E2E scenario `editor-window-size` covers the same size per capture and reuse of the
    // resized size. These cases only matter on another screen or with a corrupted setting.
    @Test("A remembered size fits a smaller screen, and an unusable one falls back to the default")
    func screenAndCorruptedSize() {
        let laptop = Size<DesktopSpace>(width: 1440, height: 875)
        let fromExternalDisplay = EditorWindowSizing.initialContentSize(
            remembered: Size(width: 2400, height: 1300), visibleFrame: laptop)
        #expect(fromExternalDisplay.width <= laptop.width * 0.92 && fromExternalDisplay.height <= laptop.height * 0.92)
        let corrupted = EditorWindowSizing.initialContentSize(
            remembered: Size(width: .nan, height: 700), visibleFrame: laptop)
        #expect(corrupted == Size(width: 1100, height: 720))
    }

    @Test("Property (200 SplitMix64 seeds): initialContentSize always fits visibleFrame and respects minimum")
    func sizingClampProperty() {
        struct SplitMix64: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        let minSize = EditorWindowSizing.minimumContentSize
        for seed in 0..<200 {
            var rng = SplitMix64(state: UInt64(seed) &+ 0x512E_0001)
            let vw = Double.random(in: 900...6016, using: &rng)
            let vh = Double.random(in: 600...3384, using: &rng)
            let visible = Size<DesktopSpace>(width: vw, height: vh)
            let remembered: Size<DesktopSpace>? =
                switch Int.random(in: 0...4, using: &rng) {
                case 0: nil
                case 1: Size(width: .infinity, height: 700)
                case 2: Size(width: -100, height: 700)
                default:
                    Size(
                        width: Double.random(in: 100...8000, using: &rng),
                        height: Double.random(in: 100...5000, using: &rng))
                }
            let result = EditorWindowSizing.initialContentSize(remembered: remembered, visibleFrame: visible)
            #expect(result.width.isFinite && result.height.isFinite)
            #expect(result.width <= vw * 0.92 + 1e-6 && result.height <= vh * 0.92 + 1e-6)
            if vw * 0.92 >= minSize.width { #expect(result.width >= minSize.width - 1e-6) }
            if vh * 0.92 >= minSize.height { #expect(result.height >= minSize.height - 1e-6) }
        }
    }
}
