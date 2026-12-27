import Foundation
import Testing

// Failure mode (AGENTS.md boundaries): Domain pulls in AppKit/UI/system frameworks, production
// code introduces unguarded crash paths or NSScreen.main, or RecortiaApp bypasses AppPresence /
// FilePanelPresenter with bare NSApp.activate() or file-panel .runModal().
@Suite("Static architecture boundary scanner (AGENTS.md)")
struct ArchitectureBoundaryScanTests {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static let allowedDomainImports: Set<String> = ["Foundation", "Synchronization"]
    static let allowedBareActivateFiles: Set<String> = [
        "RecortiaApp/App/AppPresence.swift",
        "RecortiaApp/App/CaptureMenu.swift",
        "RecortiaApp/Capture/HostingPanel.swift",
    ]
    static let allowedFilePanelModalFiles: Set<String> = [
        "RecortiaApp/App/FilePanelPresenter.swift"
    ]

    private static let fileCache = LockedFileCache()

    static func swiftFiles(under root: String, excluding excludedPrefixes: [String] = []) throws -> [String: String] {
        let key = "\(root)|\(excludedPrefixes.sorted().joined(separator: ","))"
        if let cached = fileCache.get(key) { return cached }
        let base = repository.appending(path: root)
        let rootPrefix = repository.path(percentEncoded: false)
        let prefixWithSlash = rootPrefix.hasSuffix("/") ? rootPrefix : rootPrefix + "/"
        let enumerator = try #require(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        var files: [String: String] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let full = url.path(percentEncoded: false)
            let relative = full.hasPrefix(prefixWithSlash) ? String(full.dropFirst(prefixWithSlash.count)) : full
            if excludedPrefixes.contains(where: { relative.hasPrefix($0) }) { continue }
            files[relative] = try String(contentsOf: url, encoding: .utf8)
        }
        fileCache.set(key, files)
        return files
    }

    @Test("Domain imports only Foundation and Synchronization")
    func domainImportsStayPure() throws {
        let files = try Self.swiftFiles(under: "Packages/RecortiaKit/Sources/Domain")
        #expect(files.count >= 15, "expected Domain sources, found \(files.count)")
        var violations: [String] = []
        for (path, source) in files.sorted(by: { $0.key < $1.key }) {
            let forbidden = ArchitectureBoundaryScanner.forbiddenDomainImports(
                in: source, allowed: Self.allowedDomainImports)
            if !forbidden.isEmpty {
                violations.append("\(path): \(forbidden.joined(separator: ", "))")
            }
        }
        #expect(violations.isEmpty, "forbidden Domain imports: \(violations)")
    }

    @Test("Production sources contain no fatalError, preconditionFailure, try!, or NSScreen.main")
    func noForbiddenCrashOrMainScreenAPIs() throws {
        var files = try Self.swiftFiles(under: "Packages/RecortiaKit/Sources")
        files.merge(try Self.swiftFiles(under: "RecortiaApp", excluding: ["RecortiaApp/E2E/"])) { _, new in new }
        #expect(files.count > 100, "expected production Swift files, found \(files.count)")
        var violations: [String] = []
        for (path, source) in files.sorted(by: { $0.key < $1.key }) {
            let hits = ArchitectureBoundaryScanner.forbiddenProductionTokens(in: source)
            if !hits.isEmpty {
                violations.append("\(path): \(hits.joined(separator: ", "))")
            }
        }
        #expect(violations.isEmpty, "forbidden production tokens: \(violations)")
    }

    @Test("Bare NSApp.activate stays confined to the reviewed allowlist")
    func bareActivateStaysInAllowlist() throws {
        let files = try Self.swiftFiles(under: "RecortiaApp", excluding: ["RecortiaApp/E2E/"])
        #expect(!files.isEmpty)
        for allowed in Self.allowedBareActivateFiles.sorted() {
            let source = try #require(files[allowed], "allowlisted file moved: \(allowed)")
            #expect(
                ArchitectureBoundaryScanner.containsBareNSAppActivate(source),
                "positive control: \(allowed) no longer calls NSApp.activate(")
        }
        let offenders = files.filter {
            !Self.allowedBareActivateFiles.contains($0.key)
                && ArchitectureBoundaryScanner.containsBareNSAppActivate($0.value)
        }.keys.sorted()
        #expect(offenders.isEmpty, "unreviewed NSApp.activate(: \(offenders)")
    }

    @Test("NSOpenPanel and NSSavePanel never call bare .runModal() outside FilePanelPresenter")
    func filePanelsAvoidBareRunModal() throws {
        let files = try Self.swiftFiles(under: "RecortiaApp", excluding: ["RecortiaApp/E2E/"])
        #expect(!files.isEmpty)
        let offenders = files.filter {
            !Self.allowedFilePanelModalFiles.contains($0.key)
                && ArchitectureBoundaryScanner.containsBareFilePanelRunModal($0.value)
        }.keys.sorted()
        #expect(offenders.isEmpty, "unreviewed file panel .runModal(): \(offenders)")
    }

    @Test("Planted controls prove every rule catches real violations and ignores comments")
    func plantedControls() {
        let forbiddenImports = [
            "import AppKit", "@preconcurrency import SwiftUI", "@_implementationOnly import CoreGraphics",
            "import class AppKit.NSFont", "import ScreenCaptureKit", "import Network",
            "import Vision", "import ImageIO", "import Sparkle",
            "private import AppKit", "internal import SwiftUI", "package import CoreGraphics",
            "fileprivate import Vision", "public import AppKit",
        ]
        for snippet in forbiddenImports {
            let found = ArchitectureBoundaryScanner.forbiddenDomainImports(
                in: "import Foundation\n\(snippet)\n", allowed: Self.allowedDomainImports)
            #expect(!found.isEmpty, "domain import scan missed: \(snippet)")
        }
        let cleanDomain = """
            // import AppKit
            /* import SwiftUI
               /* nested import CoreGraphics */
               import Sparkle
            */
            import Foundation
            import Synchronization
            """
        #expect(
            ArchitectureBoundaryScanner.forbiddenDomainImports(
                in: cleanDomain, allowed: Self.allowedDomainImports
            ).isEmpty)

        let forbiddenTokens = [
            #"fatalError("boom")"#,
            #"preconditionFailure("bad")"#,
            "let x = try! risky()",
            "let s = NSScreen.main",
            #"let url = "https://example.com"; fatalError("after url")"#,
            "/* outer /* inner */ still comment */ let y = try! parse()",
            #"let msg = "a \(b ?? "/*")"; fatalError("after nested interpolation")"#,
            #"let msg = "prefix \(url ?? "https://x")"; try! risky()"#,
            ##"let raw = #"a \#(b ?? "/*")"#; fatalError("after raw interpolation")"##,
        ]
        for snippet in forbiddenTokens {
            #expect(
                !ArchitectureBoundaryScanner.forbiddenProductionTokens(in: snippet).isEmpty,
                "token scan missed: \(snippet)")
        }
        let cleanTokens = """
            // fatalError("comment") try! NSScreen.main
            /// preconditionFailure("doc")
            /* fatalError("block")
               /* nested try! NSScreen.main */
               preconditionFailure("still block")
            */
            let ok = try? safe()
            let label = "not a crash"
            """
        #expect(ArchitectureBoundaryScanner.forbiddenProductionTokens(in: cleanTokens).isEmpty)

        #expect(ArchitectureBoundaryScanner.containsBareNSAppActivate("NSApp.activate()"))
        #expect(ArchitectureBoundaryScanner.containsBareNSAppActivate("NSApp.activate(ignoringOtherApps: true)"))
        #expect(ArchitectureBoundaryScanner.containsBareNSAppActivate("NSApplication.shared.activate()"))
        #expect(
            ArchitectureBoundaryScanner.containsBareNSAppActivate(
                "NSApplication.shared.activate(ignoringOtherApps: true)"))
        #expect(!ArchitectureBoundaryScanner.containsBareNSAppActivate("// NSApp.activate()"))
        #expect(!ArchitectureBoundaryScanner.containsBareNSAppActivate("/* NSApp.activate() */"))
        #expect(!ArchitectureBoundaryScanner.containsBareNSAppActivate("// NSApplication.shared.activate()"))
        #expect(!ArchitectureBoundaryScanner.containsBareNSAppActivate("AppPresence.shared.activate()"))

        let plantedModal = """
            let panel = NSSavePanel()
            if panel.runModal() == .OK { print(panel.url as Any) }
            """
        let plantedOpenModal = """
            let panel = NSOpenPanel()
            _ = panel.runModal()
            """
        let plantedMixedAlertAndPanelModal = """
            let alert = NSAlert()
            _ = alert.runModal()
            let panel = NSSavePanel()
            _ = panel.runModal()
            """
        #expect(ArchitectureBoundaryScanner.containsBareFilePanelRunModal(plantedModal))
        #expect(ArchitectureBoundaryScanner.containsBareFilePanelRunModal(plantedOpenModal))
        #expect(ArchitectureBoundaryScanner.containsBareFilePanelRunModal(plantedMixedAlertAndPanelModal))
        let cleanAlertModal = """
            let alert = NSAlert()
            _ = alert.runModal()
            """
        let cleanSheetAndAlertModal = """
            let panel = NSSavePanel()
            panel.beginSheetModal(for: window) { _ in }
            let alert = NSAlert()
            _ = alert.runModal()
            _ = NSAlert().runModal()
            """
        let cleanPrintModal = """
            let panel = NSSavePanel()
            // panel.runModal()
            /* panel.runModal() */
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
            panel.begin { _ in }
            """
        #expect(!ArchitectureBoundaryScanner.containsBareFilePanelRunModal(cleanAlertModal))
        #expect(!ArchitectureBoundaryScanner.containsBareFilePanelRunModal(cleanSheetAndAlertModal))
        #expect(!ArchitectureBoundaryScanner.containsBareFilePanelRunModal(cleanPrintModal))
    }
}

/// Thread-safe cache for loaded source trees across test methods in this suite.
private final class LockedFileCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: [String: String]] = [:]

    func get(_ key: String) -> [String: String]? {
        lock.withLock { entries[key] }
    }

    func set(_ key: String, _ value: [String: String]) {
        lock.withLock { entries[key] = value }
    }
}

/// Lexer-aware Swift comment stripper and boundary matchers. Strips `//` and nested `/* ... */`
/// comments while preserving string literals (including nested `\(... )` interpolations) so `//`
/// or `/*` inside strings does not mask trailing code.
enum ArchitectureBoundaryScanner {
    static let importPattern =
        #"(?m)^\s*(?:@\w+\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?(?:@\w+\s+)*import\s+"#
        + #"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?([A-Za-z_][A-Za-z0-9_]*)"#
    static let forbiddenTokenRules: [(label: String, pattern: String)] = [
        ("fatalError(", #"\bfatalError\s*\("#),
        ("preconditionFailure(", #"\bpreconditionFailure\s*\("#),
        ("try!", #"\btry!"#),
        ("NSScreen.main", #"\bNSScreen\s*\.\s*main\b"#),
    ]

    private static let importRegex = try! NSRegularExpression(pattern: importPattern)
    private static let compiledForbiddenRules: [(label: String, hint: String, regex: NSRegularExpression)] = [
        ("fatalError(", "fatalError", try! NSRegularExpression(pattern: #"\bfatalError\s*\("#)),
        (
            "preconditionFailure(", "preconditionFailure",
            try! NSRegularExpression(pattern: #"\bpreconditionFailure\s*\("#)
        ),
        ("try!", "try!", try! NSRegularExpression(pattern: #"\btry!"#)),
        ("NSScreen.main", "NSScreen", try! NSRegularExpression(pattern: #"\bNSScreen\s*\.\s*main\b"#)),
    ]
    private static let bareActivateRegex = try! NSRegularExpression(
        pattern: #"\b(?:NSApp|NSApplication\s*\.\s*shared)\s*\.\s*activate\s*\("#)
    private static let filePanelRegex = try! NSRegularExpression(pattern: #"\b(?:NSOpenPanel|NSSavePanel)\b"#)
    private static let runModalRegex = try! NSRegularExpression(pattern: #"\.\s*runModal\s*\(\s*\)"#)
    private static let alertDirectRegex = try! NSRegularExpression(
        pattern: #"\bNSAlert\s*\([^)]*\)\s*[?!]?\s*$"#)
    private static let identSuffixRegex = try! NSRegularExpression(
        pattern: #"([A-Za-z_][A-Za-z0-9_]*)\s*[?!]?\s*$"#)
    private static let alertDeclRegex = try! NSRegularExpression(
        pattern:
            #"(?:\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*NSAlert\b|[^=\n]*=\s*NSAlert\b)|\b([A-Za-z_][A-Za-z0-9_]*)\s*:\s*NSAlert\b)"#
    )
    private static let panelDeclRegex = try! NSRegularExpression(
        pattern:
            #"(?:\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*(?:NSOpenPanel|NSSavePanel)\b|[^=\n]*=\s*(?:NSOpenPanel|NSSavePanel)\b)|\b([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(?:NSOpenPanel|NSSavePanel)\b)"#
    )

    private static let slash: UInt8 = 0x2F
    private static let star: UInt8 = 0x2A
    private static let newline: UInt8 = 0x0A
    private static let hash: UInt8 = 0x23
    private static let quote: UInt8 = 0x22
    private static let backslash: UInt8 = 0x5C
    private static let lparen: UInt8 = 0x28
    private static let rparen: UInt8 = 0x29
    private static let space: UInt8 = 0x20

    static func stripComments(_ source: String) -> String {
        let bytes = Array(source.utf8)
        let count = bytes.count
        var output: [UInt8] = []
        output.reserveCapacity(count)
        var i = 0
        var blockDepth = 0
        var inLineComment = false

        while i < count {
            let b = bytes[i]
            if inLineComment {
                if b == newline {
                    inLineComment = false
                    output.append(newline)
                }
                i += 1
                continue
            }
            if blockDepth > 0 {
                if i + 1 < count, b == slash, bytes[i + 1] == star {
                    blockDepth += 1
                    i += 2
                } else if i + 1 < count, b == star, bytes[i + 1] == slash {
                    blockDepth -= 1
                    output.append(space)
                    i += 2
                } else {
                    if b == newline { output.append(newline) }
                    i += 1
                }
                continue
            }
            if i + 1 < count, b == slash, bytes[i + 1] == slash {
                inLineComment = true
                i += 2
                continue
            }
            if i + 1 < count, b == slash, bytes[i + 1] == star {
                blockDepth = 1
                i += 2
                continue
            }
            if b == hash || b == quote {
                if let next = copyStringLiteral(bytes, from: i, into: &output) {
                    i = next
                    continue
                }
            }
            output.append(b)
            i += 1
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func copyStringLiteral(
        _ bytes: [UInt8], from start: Int, into output: inout [UInt8]
    ) -> Int? {
        let count = bytes.count
        var hashes = 0
        var i = start
        while i < count, bytes[i] == hash {
            hashes += 1
            i += 1
        }
        guard i < count, bytes[i] == quote else { return nil }
        let multiline = i + 2 < count && bytes[i + 1] == quote && bytes[i + 2] == quote
        let quoteLength = multiline ? 3 : 1
        let openingEnd = i + quoteLength
        output.append(contentsOf: bytes[start..<openingEnd])
        i = openingEnd

        while i < count {
            if bytes[i] == backslash {
                let escapeEnd = i + 1 + hashes
                if escapeEnd < count,
                    (hashes == 0 || bytes[(i + 1)..<escapeEnd].allSatisfy { $0 == hash })
                {
                    if bytes[escapeEnd] == lparen {
                        output.append(contentsOf: bytes[i...escapeEnd])
                        i = copyInterpolation(bytes, from: escapeEnd + 1, into: &output)
                        continue
                    }
                    output.append(contentsOf: bytes[i...escapeEnd])
                    i = escapeEnd + 1
                    continue
                }
            }
            if i + quoteLength + hashes <= count,
                bytes[i..<(i + quoteLength)].allSatisfy({ $0 == quote }),
                (hashes == 0 || bytes[(i + quoteLength)..<(i + quoteLength + hashes)].allSatisfy { $0 == hash })
            {
                let closeEnd = i + quoteLength + hashes
                output.append(contentsOf: bytes[i..<closeEnd])
                return closeEnd
            }
            output.append(bytes[i])
            i += 1
        }
        return i
    }

    private static func copyInterpolation(
        _ bytes: [UInt8], from start: Int, into output: inout [UInt8]
    ) -> Int {
        let count = bytes.count
        var i = start
        var parenDepth = 1
        var blockDepth = 0
        var inLineComment = false

        while i < count, parenDepth > 0 {
            let b = bytes[i]
            if inLineComment {
                if b == newline {
                    inLineComment = false
                    output.append(newline)
                }
                i += 1
                continue
            }
            if blockDepth > 0 {
                if i + 1 < count, b == slash, bytes[i + 1] == star {
                    blockDepth += 1
                    i += 2
                } else if i + 1 < count, b == star, bytes[i + 1] == slash {
                    blockDepth -= 1
                    output.append(space)
                    i += 2
                } else {
                    if b == newline { output.append(newline) }
                    i += 1
                }
                continue
            }
            if i + 1 < count, b == slash, bytes[i + 1] == slash {
                inLineComment = true
                i += 2
                continue
            }
            if i + 1 < count, b == slash, bytes[i + 1] == star {
                blockDepth = 1
                i += 2
                continue
            }
            if b == hash || b == quote {
                if let next = copyStringLiteral(bytes, from: i, into: &output) {
                    i = next
                    continue
                }
            }
            if b == lparen {
                parenDepth += 1
            } else if b == rparen {
                parenDepth -= 1
            }
            output.append(b)
            i += 1
        }
        return i
    }

    static func forbiddenDomainImports(in source: String, allowed: Set<String>) -> [String] {
        guard source.contains("import") else { return [] }
        let code = stripComments(source)
        let range = NSRange(code.startIndex..<code.endIndex, in: code)
        var forbidden: [String] = []
        for match in importRegex.matches(in: code, range: range) {
            guard let moduleRange = Range(match.range(at: 1), in: code) else { continue }
            let module = String(code[moduleRange])
            if !allowed.contains(module) {
                forbidden.append(module)
            }
        }
        return forbidden
    }

    static func forbiddenProductionTokens(in source: String) -> [String] {
        let candidates = compiledForbiddenRules.filter { source.contains($0.hint) }
        guard !candidates.isEmpty else { return [] }
        let code = stripComments(source)
        let range = NSRange(code.startIndex..<code.endIndex, in: code)
        return candidates.compactMap { rule in
            rule.regex.firstMatch(in: code, range: range) != nil ? rule.label : nil
        }
    }

    static func containsBareNSAppActivate(_ source: String) -> Bool {
        guard source.contains("activate"), source.contains("NSApp") || source.contains("NSApplication") else {
            return false
        }
        let code = stripComments(source)
        let range = NSRange(code.startIndex..<code.endIndex, in: code)
        return bareActivateRegex.firstMatch(in: code, range: range) != nil
    }

    static func containsBareFilePanelRunModal(_ source: String) -> Bool {
        guard source.contains("runModal"), source.contains("NSOpenPanel") || source.contains("NSSavePanel") else {
            return false
        }
        let code = stripComments(source)
        let fullRange = NSRange(code.startIndex..<code.endIndex, in: code)
        guard filePanelRegex.firstMatch(in: code, range: fullRange) != nil else { return false }
        let matches = runModalRegex.matches(in: code, range: fullRange)
        guard !matches.isEmpty else { return false }
        let pureAlertNames = declaredIdentifiers(matching: alertDeclRegex, in: code)
            .subtracting(declaredIdentifiers(matching: panelDeclRegex, in: code))
        for match in matches {
            guard let range = Range(match.range, in: code) else { continue }
            let prefix = String(code[..<range.lowerBound])
            let prefixRange = NSRange(prefix.startIndex..<prefix.endIndex, in: prefix)
            if alertDirectRegex.firstMatch(in: prefix, range: prefixRange) != nil {
                continue
            }
            if let identMatch = identSuffixRegex.firstMatch(in: prefix, range: prefixRange),
                let identRange = Range(identMatch.range(at: 1), in: prefix)
            {
                if pureAlertNames.contains(String(prefix[identRange])) {
                    continue
                }
            }
            return true
        }
        return false
    }

    private static func declaredIdentifiers(matching regex: NSRegularExpression, in code: String) -> Set<String> {
        let range = NSRange(code.startIndex..<code.endIndex, in: code)
        var names: Set<String> = []
        for match in regex.matches(in: code, range: range) {
            for group in [1, 2] {
                if let r = Range(match.range(at: group), in: code) {
                    names.insert(String(code[r]))
                }
            }
        }
        return names
    }
}
