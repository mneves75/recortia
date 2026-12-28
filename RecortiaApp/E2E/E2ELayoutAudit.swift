#if DEBUG
    import AppKit
    import Domain
    import Features

    /// What is wrong with the controls a picture shows, whatever they are and in every language: one
    /// without a name, one that is cut off, one on top of another, one in the room that a fitted picture
    /// takes, one that fell out of the toolbar. A text that is cut off or on top of a control as well.
    /// `ScenarioContext.snapshot` asks for every picture, so a new window or control is checked as soon as
    /// a scenario shows it.
    @MainActor
    enum E2ELayoutAudit {
        private struct Control {
            let name: String
            let role: NSAccessibility.Role
            let frame: NSRect
            /// The part of the screen it can be seen in: the window, or the list it scrolls in.
            let visible: NSRect
            let scrolls: Bool
        }

        private static let controls: Set<NSAccessibility.Role> = [
            .button, .checkBox, .radioButton, .popUpButton, .menuButton, .slider, .textField, .incrementor, .comboBox,
            .colorWell, .disclosureTriangle,
        ]
        /// The system draws and names the parts of these.
        private static let whole: Set<NSAccessibility.Role> = [
            .incrementor, .scrollBar, .slider, .comboBox, .popUpButton,
        ]
        private static let windowButtons: Set<NSAccessibility.Subrole> = [
            .closeButton, .minimizeButton, .zoomButton, .fullScreenButton,
        ]
        /// Rounding, and the shadow or focus ring that some system controls count as theirs.
        private static let tolerance = 3.0

        static func faults(in root: NSView) -> [String] {
            guard let window = root.window else { return [] }
            E2EAccessibilityControl.wake()
            var found: [Control] = []
            var visited: Set<ObjectIdentifier> = []
            let area = window.convertToScreen(root.convert(root.bounds, to: nil))
            let canvas = canvas(in: root)
            // Its elements are what the person drew.
            if let canvas { visited.insert(ObjectIdentifier(canvas)) }
            collect(root, visible: area, scrolls: false, into: &found, visited: &visited)

            var faults: [String] = []
            if let canvas {
                let told = (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
                for view in canvas.subviews where !view.isHidden && view.isAccessibilityElement() {
                    if !told.contains(view) {
                        faults.append("\(type(of: view)) on the canvas is not told to VoiceOver")
                    }
                }
                let room = pictureRoom(of: canvas)
                for control in found {
                    let shared = control.frame.intersection(room)
                    guard shared.width > tolerance, shared.height > tolerance else { continue }
                    faults.append("“\(control.name)” at \(control.frame) is in the picture's room at \(room)")
                }
            }
            let images = found.filter { $0.role == .image }
            found.removeAll { $0.role == .image }
            for image in images where !image.scrolls {
                guard !image.visible.insetBy(dx: -tolerance, dy: -tolerance).contains(image.frame) else { continue }
                faults.append("image “\(image.name)” at \(image.frame) is cut off by \(image.visible)")
            }
            for (index, control) in found.enumerated() {
                let title = "\(control.role.rawValue) “\(control.name)”"
                if control.name.isEmpty, control.role != .staticText {
                    faults.append("\(title) at \(control.frame) has no name")
                }
                let reach = control.visible.insetBy(dx: -tolerance, dy: -tolerance)
                let isWhole =
                    control.scrolls
                    ? control.frame.minX >= reach.minX && control.frame.maxX <= reach.maxX
                    : reach.contains(control.frame)
                if !isWhole {
                    faults.append("\(title) at \(control.frame) is cut off by \(control.visible)")
                }
                // What scrolls can lie under a toolbar, where it is not seen.
                for other in found[(index + 1)...]
                where other.visible == control.visible && (control.role != .staticText || other.role != .staticText) {
                    let shared = control.frame.intersection(other.frame)
                    // A field with a button in it, or a row that is a button and holds others, is one design.
                    let isInside =
                        control.frame.insetBy(dx: -tolerance, dy: -tolerance).contains(other.frame)
                        || other.frame.insetBy(dx: -tolerance, dy: -tolerance).contains(control.frame)
                    if !isInside, shared.width > tolerance, shared.height > tolerance {
                        faults.append("\(title) at \(control.frame) covers “\(other.name)” at \(other.frame)")
                    }
                }
            }
            if let toolbar = window.toolbar, toolbar.isVisible {
                let shown = Set(toolbar.visibleItems?.map(\.itemIdentifier) ?? [])
                let gone = toolbar.items.map(\.itemIdentifier).filter { !shown.contains($0) }
                if !gone.isEmpty { faults.append("not in the toolbar at \(window.frame.width) pt: \(gone)") }
            }
            return faults
        }

        private static func canvas(in view: NSView) -> EditorCanvasView? {
            if let canvas = view as? EditorCanvasView { return canvas.isHiddenOrHasHiddenAncestor ? nil : canvas }
            return view.subviews.lazy.compactMap(canvas(in:)).first
        }

        /// Where a fitted picture can be on screen: the canvas without the strip that a fit leaves free.
        private static func pictureRoom(of canvas: EditorCanvasView) -> NSRect {
            var room = canvas.bounds
            room.size.height -= CGFloat(canvas.model.fitBottomInset)
            return canvas.window?.convertToScreen(canvas.convert(room, to: nil)) ?? .null
        }

        private static func collect(
            _ element: Any, visible: NSRect, scrolls: Bool, into found: inout [Control],
            visited: inout Set<ObjectIdentifier>
        ) {
            guard visited.count < 4096, let object = element as? NSObject,
                visited.insert(ObjectIdentifier(object)).inserted
            else { return }
            let view = object as? NSView
            if let view, view.isHiddenOrHasHiddenAncestor || view.alphaValue == 0 { return }
            func value(_ key: String) -> Any? {
                object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
            }
            let role = (value("accessibilityRole") as? String).map(NSAccessibility.Role.init(rawValue:))
            let frame = (value("accessibilityFrame") as? NSValue)?.rectValue ?? .zero
            var (visible, scrolls) = (visible, scrolls)
            if role == .scrollArea { (visible, scrolls) = (visible.intersection(frame), true) }
            let subrole = (value("accessibilitySubrole") as? String).map(NSAccessibility.Subrole.init(rawValue:))
            if let subrole, windowButtons.contains(subrole) { return }
            if let role, !frame.isEmpty, controls.contains(role) || role == .image || role == .staticText {
                // On macOS 27.0, asking a selectable text view for its label can crash AppKit.
                // Its value is the displayed text. Keep checking its frame even without a value.
                let name: String
                if role == .staticText, view != nil {
                    let text = value("accessibilityValue")
                    name = (text as? String) ?? (text as? NSAttributedString)?.string ?? ""
                } else {
                    let words = role == .staticText ? value("accessibilityValue") as? String : nil
                    name = E2EAccessibilityControl.name(of: object) ?? words ?? ""
                }
                if role != .staticText || view != nil || !name.isEmpty {
                    found.append(Control(name: name, role: role, frame: frame, visible: visible, scrolls: scrolls))
                }
            }
            if let role, whole.contains(role) { return }
            // An assistive app never meets the view inside an element that has children of its own.
            let elements = value("accessibilityChildren") as? [Any] ?? []
            let children = elements.isEmpty ? view?.subviews ?? [] : elements
            for child in children {
                collect(child, visible: visible, scrolls: scrolls, into: &found, visited: &visited)
            }
        }
    }
#endif
