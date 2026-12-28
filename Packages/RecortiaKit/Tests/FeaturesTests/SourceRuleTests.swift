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
        /// What must follow the call before the next call or function.
        var needs: String?
        /// Code the rule must find, and code it must leave alone.
        let wrong: [String]
        let right: [String]

        var testDescription: String { name }

        func violations(in source: String) throws -> Int {
            // By default a word boundary is the one of a text editor, and `a.b` is one word.
            let found = source.matches(of: try Regex(pattern).wordBoundaryKind(.simple))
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
            allowed: ["Imaging/DecodeImage.swift": 2, "App/DragChip.swift": 1],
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
            pattern: #"\bDate\(\)|\bDate\.now\b|\bCFAbsoluteTimeGetCurrent\b|\btimeIntervalSinceNow\b"#,
            allowed: [
                // The date a file or a name carries.
                "Features/LibraryModel.swift": 1, "MacPlatform/LibraryStore.swift": 2,
                "MacPlatform/ScreenCaptureService.swift": 1, "App/FilePanelPresenter.swift": 1,
                "App/AppServices.swift": 1, "Settings/SettingsView.swift": 1, "Editor/EditorWindowManager.swift": 1,
            ],
            wrong: ["let deadline = Date().addingTimeInterval(600)", "if limit.timeIntervalSinceNow < 0 {}"],
            right: ["let deadline = clock.uptime() + .seconds(600)", "Date(timeIntervalSince1970: 0)"]),
        Rule(
            name: "Waits go through the clock the tests hold",
            instead: "Clock.sleep(for:) until a deadline, and look at the deadline again after it",
            pattern: #"\bTask\.sleep\(|\basyncAfter\(|\bTimer\.scheduledTimer\(|\bTimer\(timeInterval:|\busleep\("#,
            allowed: [
                "App/AppServices.swift": 1, "Editor/EditorPreview.swift": 1,
                // These only fade, dismiss or refresh something on screen.
                "Pins/PinPanels.swift": 2, "Editor/EditorInspectorView.swift": 1, "Editor/EditorRootView.swift": 1,
                // Asks again whether another app gave a shortcut back, and whether the display changed.
                "App/AppModel.swift": 1, "MacPlatform/ScrollFrameSource.swift": 1,
            ],
            wrong: ["try await Task.sleep(for: .seconds(600))"],
            right: ["try await clock.sleep(for: deadline - clock.uptime())"]),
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
    ]

    /// The shipped code; the E2E runner and the drawn previews of Xcode are not.
    private static func shippedSources() throws -> [String: String] {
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

        let sources = try Self.shippedSources()
        try #require(sources.count > 150, "the scan found only \(sources.count) files")
        var unused = rule.allowed
        for (path, source) in sources.sorted(by: { $0.key < $1.key }) {
            let place = rule.allowed.keys.first { path.hasSuffix("/" + $0) }
            let limit = place.flatMap { rule.allowed[$0] } ?? 0
            let found = try rule.violations(in: source)
            #expect(found <= limit, "\(path): \(found) of these calls, \(limit) reviewed. Use \(rule.instead).")
            if let place, found == limit { unused[place] = nil }
        }
        #expect(unused.isEmpty, "fewer calls than reviewed, lower the numbers: \(unused)")
    }
}
