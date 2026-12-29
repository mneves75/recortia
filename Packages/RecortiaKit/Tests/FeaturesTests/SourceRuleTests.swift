import Foundation
import Testing

/// Calls that have been wrong before, each allowed only where it was reviewed. A new call anywhere else
/// fails here: use what the rule names, or add the place with the change that needs it.
///
/// Prefer a type or a behavior test to a rule. These are left because the compiler accepts the wrong call
/// and it goes wrong only sometimes, or only on somebody else's Mac.
@Suite("Calls that stay in one place")
struct SourceRuleTests {
    struct Rule: Sendable, CustomTestStringConvertible {
        let name: String
        let instead: String
        let pattern: String
        /// How often each file may do it, by the end of its path.
        var allowed: [String: Int] = [:]
        /// The folder it is about.
        var folder = ""
        /// What must follow the call before the next call or function.
        var needs: String?
        /// What a file with the call must also contain.
        var alongside: [String] = []
        /// Code the rule must find, and code it must leave alone.
        let wrong: [String]
        let right: [String]

        var testDescription: String { name }

        func violations(in source: String) throws -> Int {
            // By default a word boundary is the one of a text editor, and `a.b` is one word.
            let found = source.matches(of: try Regex(pattern).wordBoundaryKind(.simple))
            if !alongside.isEmpty, alongside.allSatisfy(source.contains) { return 0 }
            guard let needs else { return found.count }
            let end = try Regex(pattern + #"|\bfunc\b"#).wordBoundaryKind(.simple)
            return found.count { match in
                let rest = source[match.range.upperBound...]
                return !rest[..<(rest.firstMatch(of: end)?.range.lowerBound ?? rest.endIndex)].contains(needs)
            }
        }
    }

    static let rules: [Rule] = [
        Rule(
            name: "A document is changed through one path",
            instead: "EditorModel.edit, which keeps every cover on its secret",
            pattern: #"\bsession\??\.(?:perform|addSecureMask)\("#,
            allowed: [
                "Features/EditorModel.swift": 1, "Features/EditorModel+Gestures.swift": 1,
                "Editor/EditorPreview.swift": 1,
            ],
            wrong: ["_ = try? session.addSecureMask(covering: area)", "try session.perform(label) { $0 = new }"],
            right: ["edit(label) { $0.masks.append(mask) }"]),
        Rule(
            name: "Image files are decoded in one place",
            instead: "ImageDecoder, which limits the size, applies the orientation and drops the metadata",
            pattern:
                #"\bCGImageSourceCreate\w*\(|\b(?:NSImage|CIImage)\((?:contentsOf|contentsOfFile|byReferencing|data):"#,
            // One validated source, one full decode and one bounded thumbnail decode.
            allowed: ["Imaging/DecodeImage.swift": 3, "App/DragChip.swift": 1],
            wrong: ["CGImageSourceCreateWithData(data, nil)", "NSImage(contentsOf: url)"],
            right: ["ImageDecoder.decode(data)", "NSImage(cgImage: image, size: size)"]),
        Rule(
            name: "Files are written, moved and deleted in few places",
            instead: "FileSink or LibraryStore, which replace nothing and follow no link",
            pattern:
                #"\.write\(to(?:File)?:|\b(?:trashItem|moveItem|copyItem|removeItem|createDirectory|replaceItem\w*)\(at\w*:|\bcreateFile\(|\bFileHandle\(for(?:Writing|Updating)|\bO_CREAT\b"#,
            allowed: [
                "MacPlatform/LibraryStore.swift": 4, "MacPlatform/DiagnosticsLog.swift": 5,
                "MacPlatform/FileSink.swift": 4,
            ],
            wrong: ["try bytes.write(to: url, options: [.withoutOverwriting])", "fileManager.removeItem(at: url)"],
            right: ["model.trashItems([item], in: root)", "sink.write(snapshot, to: url)"]),
        Rule(
            name: "The clipboard is written in few places",
            instead: "ClipboardSink for an image, TextClipboardService for text",
            pattern: #"\b\w+\.(?:setData|setString|setPropertyList|writeObjects)\("#,
            allowed: [
                "MacPlatform/ClipboardSink.swift": 2, "Editor/EditorSystemServices.swift": 1,
                "Capture/RegionOverlay.swift": 1,
            ],
            wrong: ["NSPasteboard.general.writeObjects([image])"],
            right: ["clipboard.write(snapshot)"]),
        Rule(
            name: "An image view cannot copy its image by itself",
            instead: "allowsCutCopyPaste = false; the image leaves through ExportPipeline",
            pattern: #"\bNSImageView\(|class \w+\s*:\s*NSImageView\b"#,
            allowed: ["MacPlatform/PrintSink.swift": 1],
            needs: "allowsCutCopyPaste = false",
            wrong: ["let view = NSImageView()\nview.image = image\nfunc next() {}\nview.allowsCutCopyPaste = false"],
            right: ["let view = NSImageView()\nview.allowsCutCopyPaste = false"]),
        Rule(
            name: "Time that passes is not read from the wall clock",
            instead: "Clock.uptime(), which a changed date and a sleep of the Mac do not disturb",
            pattern: #"\bDate\(\)|\bDate\.now\b|\bCFAbsoluteTimeGetCurrent\b|\btimeIntervalSince(?:Now\b|\()"#,
            allowed: [
                // The date a file or a name carries.
                "Features/LibraryModel.swift": 1, "MacPlatform/LibraryStore.swift": 2,
                "MacPlatform/ScreenCaptureService.swift": 1, "App/FilePanelPresenter.swift": 1,
                "App/AppServices.swift": 1, "Settings/SettingsView.swift": 1, "Editor/EditorWindowManager.swift": 1,
            ],
            wrong: ["let deadline = Date().addingTimeInterval(600)", "clock.now().timeIntervalSince(startedAt)"],
            right: ["let deadline = clock.uptime() + .seconds(600)", "Date(timeIntervalSince1970: 0)"]),
        Rule(
            name: "Waits go through the clock the tests hold",
            instead: "Clock.sleep(for:) until a deadline, and look at the deadline again after it",
            pattern: #"\bTask\.sleep\(|\basyncAfter\(|\bTimer\.scheduledTimer\(|\bTimer\(timeInterval:|\busleep\("#,
            allowed: [
                "App/AppServices.swift": 1, "Editor/EditorPreview.swift": 1,
                // These only fade, dismiss or refresh something on screen. One that dismisses must check that it
                // is still the notice it was started for: the next one can look exactly the same.
                "Pins/PinPanels.swift": 2, "Editor/EditorInspectorControls.swift": 1, "Editor/EditorRootView.swift": 1,
                // Asks again whether another app gave a shortcut back, and whether the display changed.
                "App/AppModel.swift": 1, "MacPlatform/ScrollFrameSource.swift": 1,
            ],
            wrong: ["try await Task.sleep(for: .seconds(600))"],
            right: ["try await clock.sleep(for: deadline - clock.uptime())"]),
        Rule(
            name: "A context menu holds no document and no image",
            instead:
                "[weak model] or [value] in each action, and the picture behind the menu, not under it: SwiftUI never lets go of either once the menu was opened",
            pattern: #"\.contextMenu\s*(?:\{|\((?!for:))"#,
            allowed: [
                "Editor/EditorSidebarView.swift": 1, "Editor/EditorInspectorFormatSections.swift": 1,
                "Pins/PinPanels.swift": 1,
                "Library/LibraryView.swift": 1,
            ],
            wrong: [".contextMenu { Button(title) { model.deleteSelection() } }"],
            right: ["EditorArrangeCommand.contextMenu(for: model)"]),
        Rule(
            name: "Work the app starts has an owner",
            instead: "a kept task that AppModel.stopUnattendedWork ends, or a model that a lock stops",
            pattern: #"[^=\s]\s*\bTask(?:\.immediate|\.detached)?\s*(?:\([^)\n]*\))?\s*\{"#,
            allowed: [
                // Counted for Quit, or why not: `WorkInventoryTests`.
                "App/AppModel.swift": 9,
                // Asks a model that a lock and sleep stop.
                "Capture/QuickActionsPanel.swift": 1, "Editor/EditorCanvasView.swift": 1,
                "Editor/EditorWindowManager.swift": 7, "Editor/EditorInspectorImageSections.swift": 4,
                "Pins/PinPanels.swift": 2, "Library/LibraryView.swift": 4, "Scroll/ScrollUIController.swift": 2,
                "Library/LibraryWindowController.swift": 1,
                // Comes back to the main actor with an answer, or on a later turn, and looks again there.
                "App/AppPresence.swift": 1, "App/DragChip.swift": 1, "App/FilePanelPresenter.swift": 1,
                "App/GlobalShortcuts.swift": 1, "App/ObservationLoop.swift": 1, "App/StatusBarController.swift": 1,
                "App/SystemEventMonitor.swift": 1, "Capture/RegionOverlay.swift": 1, "Editor/EditorCommands.swift": 1,
                // Shows a message, or lets go of something.
                "App/MessagePresenter.swift": 1, "Capture/CaptureUIController.swift": 1,
                "App/LiveScrolling.swift": 1, "App/LiveServices.swift": 3, "Settings/SettingsView.swift": 3,
            ],
            folder: "RecortiaApp",
            wrong: ["guard ok else { return }\nTask { @MainActor [weak actions] in actions?.perform(command) }"],
            right: ["pendingChoice = Task { @MainActor [weak actions] in }", "if !Task.isCancelled { show() }"]),
        Rule(
            name: "The address of an object is not its name",
            instead: "a number that only goes up, such as renderSerial: a new object can get the address of an old one",
            pattern: #"\bObjectIdentifier\("#,
            wrong: ["let key = CacheKey(image: ObjectIdentifier(image))"],
            right: ["let key = CacheKey(serial: model.renderSerial)"]),
        Rule(
            name: "A wait ends only the notice it was started for",
            instead: "the notice's own id or serial, looked at again after the wait: the next notice can say the same",
            pattern:
                #"(?:\.sleep\(|\bwaitToDismiss\(|oticeTimer\()(?:(?!\bfunc\b|\bid ==|erial ==)[\s\S]){0,500}?(?:\bdismissNotice\(|\b(?:status|notice|message)\s*=\s*nil\b)"#,
            wrong: [
                "try? await Task.sleep(for: .seconds(4))\nif status == message { status = nil }",
                "do { try await Task.sleep(for: delay) } catch { return }\nmodel.dismissNotice()",
            ],
            right: ["try? await clock.sleep(for: .seconds(4))\nif status?.id == notice.id { status = nil }"]),
        Rule(
            name: "A message goes with the person, with its time or with the next start",
            instead: "leaving it: work that ends, or an answer that comes, is no reason to take a message away",
            pattern: #"\bnotice\s*=\s*nil\b"#,
            allowed: [
                "Features/CaptureCoordinator.swift": 2, "Features/ScrollSessionModel.swift": 2,
                "Features/EditorModel.swift": 1,
            ],
            folder: "Packages/RecortiaKit/Sources/Features",
            wrong: ["if self.notice == .freezeBusy { self.notice = nil }"],
            right: ["waitingNotice = nil", "notice = .freezeBusy"]),
        Rule(
            name: "The app does not drop the reason why something failed",
            instead: "do and catch, or the answer: what the person asked for and did not get has to be said",
            pattern: #"\btry\?(?! await Task\.sleep)|_ = await\b"#,
            allowed: [
                // Folders that cannot be read count as not chosen, and the settings show that.
                "App/AppModel.swift": 3, "App/LiveServices.swift": 2, "Settings/SettingsView.swift": 2,
                // Without them the page is not scrolled by itself, which the session says.
                "App/LiveScrolling.swift": 2,
                // The model keeps the failure, and the window shows it.
                "Library/LibraryView.swift": 3, "Editor/EditorInspectorImageSections.swift": 2,
                // Previews in Xcode.
                "Pins/PinPanels.swift": 1, "Editor/EditorPreview.swift": 1,
            ],
            folder: "RecortiaApp",
            wrong: [
                "let copy = try? await exporter.makeSanitizedSnapshot(for: source)", "_ = await model.archive(copy)",
            ],
            right: ["try? await Task.sleep(for: .seconds(4))", "let failure = await model.archive(copy)"]),
        Rule(
            name: "What the editor saves for later is known to last",
            instead: "EditorModel.keep, which says no when the settings are of a newer Recortia",
            pattern: #"\benvironment\.settings\.update\b"#,
            allowed: [
                "Features/EditorModel+Palette.swift": 1,
                // The format is a choice for now as well, and everybody sees it at once.
                "Features/EditorModel+PixelTools.swift": 1,
            ],
            folder: "Packages/RecortiaKit/Sources/Features",
            wrong: ["environment.settings.update { $0.framingRecipes = recipes }"],
            right: ["guard keep({ $0.framingRecipes = recipes }) else { throw .notSaved }"]),
        Rule(
            name: "An editor exports through one command",
            instead: "EditorWindowController.export, which refuses while another export runs, as the button does",
            pattern: #"\bmodel\.export\("#,
            // The Save panel's answer, once more to replace a file, and the command itself; a pin has its own.
            allowed: ["Editor/EditorWindowManager.swift": 3, "Pins/PinPanels.swift": 1],
            wrong: ["Task.immediate { await model.export(.copy) }"],
            right: ["export(.copy)"]),
        Rule(
            name: "What another app answers is bounded, and is its own",
            instead: "a messaging timeout on every element, and the process of every element it returns",
            pattern: #"\bAXUIElementCopy\w+\("#,
            alongside: ["AXUIElementSetMessagingTimeout(", "AXUIElementGetPid("],
            wrong: [
                "AXUIElementCopyAttributeValue(element, name, &value)\nAXUIElementSetMessagingTimeout(element, 0.05)"
            ],
            right: [
                "AXUIElementCopyAttributeValue(a, n, &v)\nAXUIElementSetMessagingTimeout(a, 1)\nAXUIElementGetPid(a, &pid)"
            ]),
        Rule(
            name: "Links are opened in few places",
            instead: "ExternalLinkOpenerService, after the host was checked",
            pattern: #"\bNSWorkspace\.shared\.open\w*\("#,
            allowed: [
                "Settings/ShortcutRecorderRow.swift": 1, "App/MessagePresenter.swift": 2, "App/AppModel.swift": 1,
                "Editor/EditorSystemServices.swift": 1,
            ],
            wrong: ["NSWorkspace.shared.open(url)"],
            right: ["links.open(url)"]),
        Rule(
            name: "Pixels are read as bytes, never bound to a wider type",
            instead: "loadUnaligned(fromByteOffset:as:)",
            pattern:
                #"\b(?:assumingMemoryBound|bindMemory|withMemoryRebound)\(to:(?!\s*UInt8\.self)|\bunsafeBitCast\("#,
            wrong: ["base.assumingMemoryBound(to: UInt32.self)"],
            right: ["base.assumingMemoryBound(to: UInt8.self)"]),
        Rule(
            name: "A pointer into data is used while the data is held",
            instead: "withExtendedLifetime(data) around every use of the pointer",
            pattern: #"\bCFDataGetBytePtr\("#,
            needs: "withExtendedLifetime(",
            wrong: ["let p = CFDataGetBytePtr(data)\nreturn p[3]"],
            right: ["let p = CFDataGetBytePtr(data)\nreturn withExtendedLifetime(data) { p[3] }"]),
        Rule(
            name: "The compressor's state keeps its address",
            instead: "withUnsafeMutablePointer(to: &stream) around every call",
            pattern: #"\b(?:deflate|inflate)\w*\(\s*&"#,
            wrong: ["deflate(&stream, flush)", "inflateInit2_(\n    &stream, 15)"],
            right: ["deflate(strm, flush)"]),
        Rule(
            name: "What a control may do is decided in the model",
            instead: "a can… property of the model, which AvailabilityTests holds to what the command does",
            pattern:
                #"\.disabled\([^\n]*\b(?:isExporting|isMaskingPending|isClosed|textEditing|showsOutputPreview|isActing|\w+ == \.running)\b"#,
            allowed: [
                // Every field and button of the inspector while masks are drawn, and the two readers of the image.
                "Editor/EditorInspectorView.swift": 1, "Editor/EditorInspectorImageSections.swift": 1,
                // The buttons beside the one that is acting.
                "Capture/QuickActionsPanel.swift": 1,
            ],
            wrong: [".disabled(model.isExporting)", ".disabled(model.showsOutputPreview || model.textEditing != nil)"],
            right: [".disabled(!model.canStartExport)", ".disabled(selection == nil)"]),
        Rule(
            name: "Work that a click asks for starts in that click",
            instead: "Task.immediate, so nothing such as a lock comes between the click and its admission",
            pattern: #"\bTask\s*\{\s*(?:@MainActor\s*)?(?:\[[^\]]*\]\s*)?(?:in\s*)?await\b"#,
            allowed: [
                // No click: a timer, a stream that ends, a cache to clear, a menu that opens a window.
                "Features/ScrollSessionModel.swift": 2, "Features/CaptureCoordinator.swift": 4,
                "Features/Diagnostics.swift": 1,
                "Features/QuickActionsModel.swift": 1, "Settings/SettingsView.swift": 1,
                "MacPlatform/ScrollFrameSource.swift": 2, "App/LiveScrolling.swift": 1, "App/LiveServices.swift": 2,
                "App/AppModel.swift": 2,
                // A dialog that the panel can cancel. The click that led to it was admitted before.
                "Capture/QuickActionsPanel.swift": 1,
            ],
            wrong: [
                "Task { await model.export(request) }", "Task { [weak self] in await self?.save() }",
                "Task { @MainActor in await model.save() }",
            ],
            right: ["Task.immediate { await model.export(request) }"]),
        Rule(
            name: "What was done is told, also after a lock",
            instead:
                "a report of the outcome, which says nothing for .canceled; look for the cancellation before more is started",
            pattern: #"\bguard !Task\.isCancelled else \{ return \}"#,
            // It reads a thumbnail: nobody waits for it any more.
            allowed: ["Library/LibraryView.swift": 1],
            folder: "RecortiaApp",
            wrong: ["guard !Task.isCancelled else { return }\nself?.report(outcome.exports)"],
            right: ["guard !Task.isCancelled else { return nil }"]),
        Rule(
            name: "A menu command finds its editor when it is chosen",
            instead: "EditorCommands.targetEditor(): the menu was built for the editor that was in front then",
            pattern: #"\beditor\?\.\w+\("#,
            folder: "RecortiaApp/Editor",
            wrong: ["editor?.toggle(.sidebar)"],
            right: ["let model = editor?.model", "EditorCommands.targetEditor()?.toggle(.sidebar)"]),
        Rule(
            name: "The windows of the app are counted in few places",
            instead: "the windows that are meant, by name: this list also has pins, menus and what macOS adds",
            pattern: #"\bNSApp\.(?:windows|orderedWindows)\b|\bNSWindow\.windowNumbers\("#,
            allowed: [
                "App/AppPresence.swift": 5, "App/SpacePolicy.swift": 1, "App/LiveServices.swift": 1,
                "Capture/CaptureWindowVisibility.swift": 1,
            ],
            wrong: ["NSApp.windows.forEach { $0.orderOut(nil) }", "NSWindow.windowNumbers(options: [])"],
            right: ["quickActionsUI?.panel"]),
        Rule(
            name: "Work is not added to a group that was canceled",
            instead: "addTaskUnlessCancelled",
            pattern: #"\.addTask\s*(?:\(|\{)"#,
            wrong: ["group.addTask { try await scan(tile) }"],
            right: ["group.addTaskUnlessCancelled { try await scan(tile) }"]),
        Rule(
            name: "Things are sorted by a key",
            instead:
                "a key that is computed for each one; with a tolerance, a before b and b before c do not give an order",
            pattern:
                #"\bsort(?:ed)?\s*(?:\(by:\s*)?\{[^{}]*\babs\([^()]*-[^()]*\)\s*<|\bsort(?:ed)?\(by:\s*[\w.]+\)"#,
            wrong: [
                "boxes.sorted { abs($0.minY - $1.minY) < 4 ? $0.minX < $1.minX : $0.minY < $1.minY }",
                "boxes.sorted(by: Self.readingOrder)",
            ],
            right: ["boxes.sorted { ($0.row, $0.minX) < ($1.row, $1.minX) }"]),
        Rule(
            name: "The host of a link is read as it was written",
            instead: "host(percentEncoded: true): a decoded one can look like another site",
            pattern: #"\.host\b(?!\(percentEncoded: true\))"#,
            // It compares with one constant host, and builds a link of its own.
            allowed: ["MacPlatform/GitHubUploader.swift": 2],
            wrong: ["Text(url.host() ?? link)", "url.host(percentEncoded: false)"],
            right: ["url.host(percentEncoded: true)"]),
        Rule(
            name: "File panels are shown by one presenter, or as a sheet",
            instead: "FilePanelPresenter, which brings the panel to the Space and the display in use",
            pattern: #"\b\w*[pP]anel\.(?:runModal|begin)\("#,
            allowed: ["App/FilePanelPresenter.swift": 2],
            wrong: ["guard panel.runModal() == .OK else { return }"],
            right: ["await FilePanelPresenter.present(panel)", "panel.beginSheetModal(for: window) { _ in }"]),
        Rule(
            name: "The display is chosen in one place",
            instead: "ScreenChoice, which takes the display of the pointer or of the capture, edges included",
            pattern: #"\bNSScreen\.(?:main|screens|deepest)\b"#,
            allowed: [
                "App/ScreenChoice.swift": 1, "Capture/RegionOverlay.swift": 1, "MacPlatform/DesktopGeometry.swift": 1,
            ],
            wrong: ["let screen = NSScreen.main"],
            right: ["ScreenChoice.screen(displayID: id)"]),
        Rule(
            name: "A window of its own kind says whether macOS may move it",
            instead: "constrainFrameRect and no restoring for one that covers a display, or a line here",
            pattern: #"\bclass \w+[^\n{]*:\s*NS(?:Panel|Window)\b"#,
            // macOS may keep these on a display, and bring them back there.
            allowed: [
                "Pins/PinPanels.swift": 1, "Capture/HostingPanel.swift": 1, "Editor/EditorWindowManager.swift": 1,
                "App/DragChip.swift": 1,
            ],
            alongside: ["override func constrainFrameRect(", "isRestorable = false", #"setFrameAutosaveName("")"#],
            wrong: ["final class CoverWindow: NSPanel {\n    init() { isRestorable = false }\n}"],
            right: [
                """
                final class CoverWindow: NSPanel {
                    init() { isRestorable = false; setFrameAutosaveName("") }
                    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
                }
                """
            ]),
        Rule(
            name: "What is drawn follows the accessibility settings",
            instead: "drawing everything again at accessibilityDisplayOptionsDidChangeNotification",
            pattern: #"\baccessibilityDisplayShould(?!ReduceMotion)\w+"#,
            // Increase Contrast changes the appearance, and views that draw with these do it again then.
            allowed: ["Editor/EditorCanvasView.swift": 1, "App/DesignTokens.swift": 1],
            alongside: ["accessibilityDisplayOptionsDidChangeNotification"],
            wrong: ["let dimming = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 0.5 : 0.3"],
            right: ["if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return }"]),
        Rule(
            name: "What everybody asks is observable",
            instead: "@Observable, or nobody who asked hears of a change",
            pattern:
                #"(?m)^(?!@Observable$)[^\n]*\n(?:private )?final class (?!\w+: ObservableObject)[^\n]*\{\s*static let shared\b"#,
            folder: "RecortiaApp",
            wrong: ["@MainActor\nfinal class AppPresence {\n    static let shared = AppPresence()"],
            right: ["@MainActor\n@Observable\nfinal class AppPresence {\n    static let shared = AppPresence()"]),
        Rule(
            name: "The person's answer is awaited in one place",
            instead: "CancellableModalPrompt, which drops an answer nobody acted on before a lock",
            pattern: #"\bwith(?:Checked|Unsafe)(?:Throwing)?Continuation\b"#,
            allowed: ["App/FilePanelPresenter.swift": 1],
            folder: "RecortiaApp",
            wrong: ["await withCheckedContinuation { answer in alert.beginSheetModal(for: window) { _ in } }"],
            right: ["await CancellableModalPrompt().run(begin: begin, dismiss: dismiss)"]),
        Rule(
            name: "The keyboard is taken in few places",
            instead: "orderFrontRegardless for what the person did not ask for",
            pattern: #"\bmakeKeyAndOrderFront\(|\bmakeKey\(\)|\bNSApp\.activate\("#,
            allowed: [
                "App/DragChip.swift": 1, "Pins/PinPanels.swift": 1, "Capture/HostingPanel.swift": 2,
                "Capture/RegionOverlay.swift": 2, "Capture/CaptureUIController.swift": 1, "App/CaptureMenu.swift": 1,
                "App/StatusBarController.swift": 1, "App/AppPresence.swift": 3,
            ],
            wrong: ["panel.makeKeyAndOrderFront(nil)", "NSApp.activate()"],
            right: ["panel.orderFrontRegardless()"]),
        Rule(
            name: "News from other processes arrives while the app is not active",
            instead: "suspensionBehavior: .deliverImmediately; without it a lock is told once the app is active again",
            pattern: #"\bDistributedNotificationCenter\b"#,
            alongside: ["suspensionBehavior: .deliverImmediately"],
            wrong: ["DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) {}"],
            right: [
                "DistributedNotificationCenter.default().addObserver(self, selector: s, name: n, object: nil, suspensionBehavior: .deliverImmediately)"
            ]),
        Rule(
            name: "Sections open through one control",
            instead: "InspectorDisclosureButton, whose title opens it and which tells VoiceOver its state",
            pattern: #"\bDisclosureGroup\b|\.rotationEffect\("#,
            allowed: ["Editor/EditorInspectorFormatSections.swift": 1],
            wrong: ["DisclosureGroup(isExpanded: $isOpen) {}"],
            right: ["InspectorDisclosureButton(title: title, expanded: $isOpen)"]),
        Rule(
            name: "What replaces a missing name is translated",
            instead: "String(localized:)",
            pattern: #"\b(?:Text|Label|Button|Toggle|LabeledContent)\([^"\n]*\?\?\s*""#,
            wrong: [#"Text(item.folderName ?? "Unfiled")"#],
            right: [#"Text(item.folderName ?? String(localized: "Unfiled"))"#]),
        Rule(
            name: "Fonts are matched before they are created",
            instead: "TextLayout, which checks that the created font is the one it asked for",
            pattern: #"\bNSFont\(descriptor:|\bCTFontCreateWithFontDescriptor\w*\(|\bNSFont\(name:"#,
            allowed: ["Imaging/TextLayout.swift": 1],
            wrong: ["NSFont(descriptor: descriptor, size: size)"],
            right: ["TextLayout.font(for: appearance, size: size)"]),
        Rule(
            name: "What runs has a name",
            instead: "a label for VoiceOver, which else says only that something is busy",
            pattern: #"\bProgressView\(\)"#,
            needs: ".accessibilityLabel(",
            wrong: ["ProgressView().controlSize(.small)\nText(name).accessibilityHint(hint)"],
            right: [
                #"ProgressView().accessibilityLabel(Text("Loading languages"))"#, #"ProgressView("Finding windows…")"#,
            ]),
        Rule(
            name: "What another app can change is read each time the person comes back",
            instead: "onEachVisit; read only when it appears, a pane stays wrong after a visit to System Settings",
            pattern: #"\.onAppear\b|\.task\b"#,
            // Clears the menu bar's badge, and the languages of this Mac.
            allowed: ["Settings/SettingsView.swift": 2, "Settings/GitHubUploadSettings.swift": 1],
            folder: "RecortiaApp/Settings",
            wrong: [".onAppear { loginItem?.refresh() }", ".task { fileExists = await diagnostics.fileExists() }"],
            right: [".onEachVisit(perform: refresh)"]),
        Rule(
            name: "Files are read with a limit",
            instead: "LibraryStore.readBoundedLibraryFile or ImageDecoder, which stop at a size",
            pattern: #"\b(?:Data|NSData|String|NSString)\(contentsOf\w*:|\breadToEnd\(|\breadDataToEndOfFile\("#,
            wrong: ["let data = try Data(contentsOf: url)"],
            right: ["try reader.read(url, atMost: limit)"]),
    ]

    /// The shipped code; the E2E runner and the drawn previews of Xcode are not.
    private static let shippedSources = Result {
        var sources: [String: String] = [:]
        for folder in ["Packages/RecortiaKit/Sources", "RecortiaApp"] {
            for (path, source) in try SwiftSource.files(in: folder)
            where !path.hasPrefix("E2E/") && !path.hasPrefix("RecortiaFixtures/") {
                sources["\(folder)/\(path)"] = source
            }
        }
        return sources
    }

    @Test("Each call is only where it was reviewed", arguments: rules)
    func rule(_ rule: Rule) throws {
        for example in rule.wrong { #expect(try rule.violations(in: example) > 0, "not found: \(example)") }
        for example in rule.right { #expect(try rule.violations(in: example) == 0, "found: \(example)") }

        let sources = try Self.shippedSources.get()
        try #require(sources.count > 150, "the scan found only \(sources.count) files")
        var unused = rule.allowed
        for (path, source) in sources.sorted(by: { $0.key < $1.key }) where path.hasPrefix(rule.folder) {
            let place = rule.allowed.keys.first { path.hasSuffix("/" + $0) }
            let limit = place.flatMap { rule.allowed[$0] } ?? 0
            let found = try rule.violations(in: source)
            #expect(found <= limit, "\(path): \(found) of these calls, \(limit) reviewed. Use \(rule.instead).")
            if let place, found == limit { unused[place] = nil }
        }
        #expect(unused.isEmpty, "fewer calls than reviewed, lower the numbers: \(unused)")
    }
}
