import AppKit
import Domain
import SwiftUI

/// The chrome's shared shape, motion, spacing, and Liquid Glass tokens (macOS 26 Tahoe HIG).
/// Window corners stay the system's; nothing here hard-codes system window chrome.
enum DesignTokens {
    enum Radius {
        /// Small chips, swatches, tiles, and badges.
        static let control: CGFloat = 8
        /// Embedded media cards (thumbnails, library grid items, drag preview).
        static let card: CGFloat = 12
        /// Grouped boxes, notices, and inset containers.
        static let container: CGFloat = 14
        /// Floating Liquid Glass panels and popovers.
        static let panel: CGFloat = 20
        /// Full capsule corner radius for pill HUDs.
        static let pill: CGFloat = 999
    }

    /// The only paddings and spacings.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 20
    }

    enum Motion {
        /// Crisp spring for hover reveals, controls, and toolbar transitions; `nil` when Reduce Motion is on.
        static func snappy(reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.84)
        }

        /// Smooth morphing spring for Liquid Glass container layout shifts; `nil` when Reduce Motion is on.
        static func fluid(reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.82)
        }
    }

    /// One selection idiom everywhere: list rows, tiles and swatches.
    static let selection = Color.accentColor

    /// Subtle adaptive rim hairline framing floating cards and media previews against glass.
    static func hairlineColor(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return colorScheme == .dark ? Color.white.opacity(0.32) : Color.black.opacity(0.28)
        }
        return colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
    }

    /// Adaptive hairline stroke in AppKit views.
    static func hairlineNSColor(for appearance: NSAppearance) -> NSColor {
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)
    }
}

extension View {
    /// Floating HUD surface styling (material + subtle specular rim, or solid ground under Reduce
    /// Transparency) that stays crisp across live macOS appearances and `NSWindow.appearance` changes.
    func floatingHUDStyle(cornerRadius: CGFloat = DesignTokens.Radius.container, capsule: Bool = false) -> some View {
        modifier(FloatingHUDModifier(cornerRadius: cornerRadius, isCapsule: capsule))
    }

    /// Inline notice styling: crisp translucent capsule/rounded card with Reduce Transparency fallback.
    func noticeStyle() -> some View {
        padding(.horizontal, DesignTokens.Space.m)
            .padding(.vertical, DesignTokens.Space.xs + 2)
            .floatingHUDStyle(cornerRadius: DesignTokens.Radius.container)
    }

    /// Subtle adaptive 0.5–1 pt hairline framing media previews inside floating panels.
    func mediaCardBorder(cornerRadius: CGFloat = DesignTokens.Radius.card) -> some View {
        modifier(MediaCardBorderModifier(cornerRadius: cornerRadius))
    }
}

private struct FloatingHUDModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isCapsule: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if isCapsule {
            content.modifier(FloatingHUDBackground(shape: Capsule(), reduceTransparency: reduceTransparency))
        } else {
            content.modifier(
                FloatingHUDBackground(
                    shape: RoundedRectangle(cornerRadius: cornerRadius), reduceTransparency: reduceTransparency))
        }
    }
}

private struct FloatingHUDBackground<GlassShape: InsettableShape>: ViewModifier {
    let shape: GlassShape
    let reduceTransparency: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        content
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(.ultraThinMaterial)
                        .overlay(shape.fill(Color(white: isDark ? 0.14 : 0.96).opacity(0.65)))
                }
            }
            .overlay {
                if !reduceTransparency && contrast != .increased {
                    shape.strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(isDark ? 0.20 : 0.58), location: 0),
                                .init(color: .white.opacity(isDark ? 0.05 : 0.18), location: 0.55),
                                .init(color: .white.opacity(isDark ? 0.08 : 0.28), location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.75)
                } else {
                    // Reduce Transparency or Increase Contrast: a plain adaptive keyline.
                    shape.strokeBorder(
                        DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast), lineWidth: 1)
                }
            }
    }
}

private struct MediaCardBorderModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(
                    DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast),
                    lineWidth: contrast == .increased ? 1.0 : 0.5)
        }
    }
}

extension Rect {
    var cg: CGRect { CGRect(x: origin.x, y: origin.y, width: size.width, height: size.height) }
}

extension RGBA {
    func nsColor(alpha: CGFloat? = nil) -> NSColor {
        NSColor(
            srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255,
            alpha: alpha ?? CGFloat(a) / 255)
    }
}
