import AppKit
import SwiftUI

/// Hosts AppKit controls over a bottom-sibling `NSGlassEffectView` backdrop so pure-AppKit panels
/// (such as `DragChipPanel`) gain macOS 26 Liquid Glass depth while preserving AppKit dark-mode
/// control rendering under both live composition and offscreen snapshots.
@MainActor
final class LiquidGlassBackdropView: NSView {
    let glassView = NSGlassEffectView()
    let contentContainer = NSView()

    init(cornerRadius: CGFloat = DesignTokens.Radius.panel, style: NSGlassEffectView.Style = .regular) {
        super.init(frame: .zero)
        glassView.style = style
        glassView.cornerRadius = cornerRadius
        glassView.autoresizingMask = [.width, .height]
        contentContainer.autoresizingMask = [.width, .height]
        addSubview(glassView)
        addSubview(contentContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var fittingSize: NSSize {
        contentContainer.subviews.first?.fittingSize ?? super.fittingSize
    }

    override var intrinsicContentSize: NSSize {
        contentContainer.subviews.first?.intrinsicContentSize ?? super.intrinsicContentSize
    }

    override func layout() {
        super.layout()
        glassView.frame = bounds
        contentContainer.frame = bounds
        for subview in contentContainer.subviews {
            subview.frame = contentContainer.bounds
        }
    }
}

/// Container view controller that places a bottom-sibling `NSGlassEffectView` behind a child
/// `NSHostingController` view. Using a sibling backdrop rather than `NSGlassEffectView.contentView`
/// preserves native Liquid Glass refraction on screen while keeping SwiftUI/AppKit foreground colors
/// synced when a window switches between `.aqua` and `.darkAqua`.
@MainActor
final class LiquidGlassBackdropContainerController: NSViewController {
    let childController: NSViewController
    private let backdropView: LiquidGlassBackdropView
    private let usesCapsuleCornerRadius: Bool

    init(
        child: NSViewController,
        cornerRadius: CGFloat = DesignTokens.Radius.panel,
        capsule: Bool = false,
        style: NSGlassEffectView.Style = .regular
    ) {
        self.childController = child
        self.usesCapsuleCornerRadius = capsule
        self.backdropView = LiquidGlassBackdropView(cornerRadius: cornerRadius, style: style)
        super.init(nibName: nil, bundle: nil)
        addChild(child)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        childController.view.autoresizingMask = [.width, .height]
        backdropView.contentContainer.addSubview(childController.view)
        view = backdropView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        preferredContentSize = childController.preferredContentSize
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if usesCapsuleCornerRadius {
            let target = max(0, view.bounds.height / 2)
            if abs(backdropView.glassView.cornerRadius - target) > 0.25 {
                backdropView.glassView.cornerRadius = target
            }
        }
    }

    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        preferredContentSize = viewController.preferredContentSize
    }
}
