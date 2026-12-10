import Foundation

/// Pure state machine governing click-through pin hover-fade monitoring and pointer opacity
/// (`PinPanelController`).
///
/// Proved safety invariants (`specs/tla/PinHoverFade.tla`):
/// - Closed or non-click-through pins never keep an active hover monitor or faded opacity.
/// - Stale monitor generations are ignored and cannot resurrect fade after click-through disables
///   or the pin closes.
public struct PinHoverFadeStateMachine: Sendable, Equatable {
    public enum ReconfigureEffect: Sendable, Equatable {
        case stopMonitor
        case keepMonitor
        case startMonitor(generation: UInt64, isFaded: Bool)
    }

    public private(set) var isClosed: Bool = false
    public private(set) var isClickThrough: Bool = false
    public private(set) var pointerInside: Bool = false
    public private(set) var isFaded: Bool = false
    public private(set) var monitorActive: Bool = false
    public private(set) var generation: UInt64 = 0

    public init() {}

    @discardableResult
    public mutating func reconfigure(isClickThrough: Bool, pointerInside: Bool) -> ReconfigureEffect {
        self.isClickThrough = isClickThrough
        guard !isClosed, isClickThrough else {
            self.pointerInside = pointerInside
            generation &+= 1
            monitorActive = false
            isFaded = false
            return .stopMonitor
        }
        if monitorActive {
            return .keepMonitor
        }
        self.pointerInside = pointerInside
        generation &+= 1
        monitorActive = true
        isFaded = pointerInside
        return .startMonitor(generation: generation, isFaded: isFaded)
    }

    @discardableResult
    public mutating func pointerMoved(inside: Bool, generation: UInt64) -> Bool {
        guard !isClosed, isClickThrough, monitorActive, generation == self.generation else { return false }
        pointerInside = inside
        let changed = isFaded != inside
        isFaded = inside
        return changed
    }

    public mutating func close() {
        isClosed = true
        generation &+= 1
        monitorActive = false
        isFaded = false
    }
}
