// Switches a hosted Mac's display to its smallest mode of at least 1600 by 1000 points. The default
// one is too small for the editor windows the E2E scenarios open. Only .github/workflows/e2e.yml
// runs this; the change ends with the login session.
import CoreGraphics
import Foundation

let display = CGMainDisplayID()
let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
let modes = (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode]) ?? []
let large = modes.filter { $0.isUsableForDesktopGUI() && $0.width >= 1600 && $0.height >= 1000 }
guard let mode = large.min(by: { $0.width * $0.height < $1.width * $1.height }) else {
    print("hosted-display: no mode of at least 1600 by 1000 points")
    exit(1)
}
var configuration: CGDisplayConfigRef?
guard CGBeginDisplayConfiguration(&configuration) == .success,
    CGConfigureDisplayWithDisplayMode(configuration, display, mode, nil) == .success,
    CGCompleteDisplayConfiguration(configuration, .forSession) == .success
else {
    print("hosted-display: could not switch to \(mode.width)x\(mode.height)")
    exit(1)
}
print("hosted-display: \(CGDisplayBounds(display).size)")
