import Foundation

/// Pure state machine governing editor sidebar/inspector panes and Focus Mode snapshot restoration
/// (`EditorWindowController` / `PaneCoordinator`).
///
/// Proved safety invariants (`specs/tla/EditorFocusMode.tla`):
/// - Saved pre-focus pane state exists only while both sidebar and inspector are collapsed.
/// - Manual pane toggles clear any saved Focus Mode snapshot so exiting later restores predictably.
public struct EditorFocusModeStateMachine: Sendable, Equatable {
    public struct PaneSnapshot: Sendable, Equatable {
        public let sidebarCollapsed: Bool
        public let inspectorCollapsed: Bool

        public init(sidebarCollapsed: Bool, inspectorCollapsed: Bool) {
            self.sidebarCollapsed = sidebarCollapsed
            self.inspectorCollapsed = inspectorCollapsed
        }
    }

    public private(set) var sidebarCollapsed: Bool = false
    public private(set) var inspectorCollapsed: Bool = false
    public private(set) var preFocusCollapsed: PaneSnapshot?

    public init(sidebarCollapsed: Bool = false, inspectorCollapsed: Bool = false) {
        self.sidebarCollapsed = sidebarCollapsed
        self.inspectorCollapsed = inspectorCollapsed
    }

    public var isFocusModeActive: Bool {
        sidebarCollapsed && inspectorCollapsed
    }

    public mutating func toggleFocusMode() -> PaneSnapshot {
        if isFocusModeActive {
            let restored = preFocusCollapsed ?? PaneSnapshot(sidebarCollapsed: false, inspectorCollapsed: false)
            sidebarCollapsed = restored.sidebarCollapsed
            inspectorCollapsed = restored.inspectorCollapsed
            preFocusCollapsed = nil
        } else {
            preFocusCollapsed = PaneSnapshot(
                sidebarCollapsed: sidebarCollapsed, inspectorCollapsed: inspectorCollapsed)
            sidebarCollapsed = true
            inspectorCollapsed = true
        }
        return PaneSnapshot(sidebarCollapsed: sidebarCollapsed, inspectorCollapsed: inspectorCollapsed)
    }

    public mutating func toggleSidebar() -> Bool {
        sidebarCollapsed.toggle()
        preFocusCollapsed = nil
        return sidebarCollapsed
    }

    public mutating func toggleInspector() -> Bool {
        inspectorCollapsed.toggle()
        preFocusCollapsed = nil
        return inspectorCollapsed
    }

    public mutating func syncCollapsed(sidebar: Bool, inspector: Bool) {
        sidebarCollapsed = sidebar
        inspectorCollapsed = inspector
    }
}
