import Domain
import Features
import MacPlatform

/// Answers for the capture that runs now. The app's windows name the capture they were shown for; only
/// tests may leave it out.
extension CaptureCoordinator {
    @discardableResult
    func commitRegion(_ rect: Rect<DesktopSpace>, on display: DisplayInfo) -> Bool {
        commitRegion(rect, on: display, for: requestID)
    }

    @discardableResult
    func commitSelection(_ target: CaptureTarget) -> Bool { commitSelection(target, for: requestID) }

    func toggleRegionFreeze(on display: DisplayInfo?) { toggleRegionFreeze(on: display, for: requestID) }

    @discardableResult
    func switchToWindowSelection() -> Bool { switchToWindowSelection(for: requestID) }
}
