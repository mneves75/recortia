import CoreGraphics
import Testing

@testable import Features

// Failure modes (ADR-007 amendment, FR-09): a click-through pin that is not on top, which clicks
// would bury behind the window they reach; a click-through pin nothing can unlock; Unlock All
// offered with nothing to unlock, or missing while a pin ignores the mouse; a new pin that
// inherits a locked state and starts out unreachable.
@Suite("Pin Keep on Top and click-through (ADR-007 amendment)")
@MainActor
struct PinLayeringTests {
    private func addPin(_ h: PinsHarness) throws -> PinID {
        try h.model.add(try #require(makeImage()), source: nil, displayScale: 1)
    }

    @Test("Unlock All Pins is available only while a pin is click-through")
    func unlockAvailability() throws {
        let h = PinsHarness()
        #expect(!h.model.hasClickThroughPin, "no pins")
        let first = try addPin(h)
        let second = try addPin(h)
        h.model.setKeepsOnTop(true, for: first)
        #expect(!h.model.hasClickThroughPin, "on top but still interactive")
        h.model.setClickThrough(true, for: first)
        #expect(h.model.hasClickThroughPin)
        h.model.setKeepsOnTop(true, for: second)
        h.model.setClickThrough(true, for: second)
        h.model.setClickThrough(false, for: first)
        #expect(h.model.hasClickThroughPin, "one locked pin is enough")
        h.model.close(second)
        #expect(!h.model.hasClickThroughPin, "closing the last locked pin leaves nothing to unlock")
    }
}
