import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

/// Private text is written in more ways than a list of examples holds: another separator, another
/// script, a glued neighbour, a position far into a long line, a cut in the middle. Each rule here is
/// checked on generated items in generated surroundings, so a pattern, a window or a shortcut added
/// later is held to all of them.
@Suite("SensitiveText: every way an item can be written and placed")
struct SensitiveTextPropertyTests {
    static let everyKind = Set(SensitiveTextKind.allCases)

    @Test("An item is covered from its first to its last character, whatever surrounds it", arguments: 0..<8)
    func coversEveryItemWhole(group: Int) throws {
        let matcher = try SensitiveTextMatcher.shared.get()
        for index in 0..<1500 {
            let seed = UInt64(group * 1500 + index)
            var text = PrivateText(seed: seed)
            let item = text.item()
            let before = text.lead(for: item) + text.before(item), after = text.after(item)
            let line = before + item.text + after
            let source = line as NSString
            let start = (before as NSString).length
            let planted = NSRange(location: start, length: (item.text as NSString).length)
            let matches = matcher.matches(in: line, kinds: Self.everyKind)
            let holding = matches.filter { NSIntersectionRange($0.range, planted).length > 0 }
            let covered = holding.reduce(0) { $0 + NSIntersectionRange($1.range, planted).length }
            #expect(
                covered == planted.length,
                """
                seed \(seed): \(item.kind) “\(item.text)” at \(start) after “\(before.suffix(12))” and before \
                “\(after.prefix(12))”: covered \(holding.map { source.substring(with: $0.range) })
                """)
            var end = 0
            for match in matches {
                #expect(match.range.location >= end && NSMaxRange(match.range) <= source.length, "seed \(seed)")
                #expect(source.rangeOfComposedCharacterSequences(for: match.range) == match.range, "seed \(seed)")
                end = NSMaxRange(match.range)
            }
            guard item.kind == .email || item.kind == .credential else { continue }
            // What is glued to an address can name its owner too: nothing of the word stays visible.
            for match in holding {
                let next = NSMaxRange(match.range)
                let edges = [match.range.location - 1, next].filter { $0 >= 0 && $0 < source.length }
                for edge in edges {
                    let neighbour = source.substring(with: source.rangeOfComposedCharacterSequence(at: edge))
                    let isSpace = neighbour.allSatisfy { $0.isWhitespace }
                    #expect(isSpace, "seed \(seed): “\(neighbour)” stays next to \(item.text)")
                }
            }
        }
    }

    @Test("An item the recognizer returns in pieces is covered in one of the readings")
    func coversAnItemInPieces() throws {
        let matcher = try SensitiveTextMatcher.shared.get()
        for seed in UInt64(0)..<12_000 {
            var text = PrivateText(seed: seed)
            let item = text.item()
            let pieces = text.pieces(of: item)
            let found = fragmentReadings(pieces).contains { line in
                matcher.matches(in: line.text, kinds: Self.everyKind).contains { match in
                    let read = (line.text as NSString).substring(with: match.range)
                    return read.filter { !$0.isWhitespace }.contains(item.text.filter { !$0.isWhitespace })
                }
            }
            #expect(found, "seed \(seed): \(item.text) in \(pieces.map { "\($0.isGlued ? "+" : "_")\($0.text)" })")
        }
    }

    @Test("Every item that was found is covered, or the whole sweep fails", arguments: 0..<4)
    func nothingFoundIsDropped(part: UInt64) async throws {
        var random = SeededGenerator(seed: 0xF0D + part)
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        var covered = 0, refused = 0
        for trial in 0..<1_500 {
            let found: [SensitiveTextScanner.BoxedMatch] = (0..<Int.random(in: 0...5, using: &random)).map { _ in
                var box = CGRect(
                    x: Double.random(in: -20...790, using: &random), y: Double.random(in: -20...490, using: &random),
                    width: Double.random(in: 1...300, using: &random), height: Double.random(in: 1...40, using: &random)
                )
                // What a recognizer can return when it does not know where the text is.
                switch Int.random(in: 0...40, using: &random) {
                case 0: box = .null
                case 1: box = .infinite
                case 2: box.origin.x = .nan
                case 3: box.size = .zero
                case 4: box.origin.y = 5_000
                case 5: box.size.width = .infinity
                default: break
                }
                return (SensitiveTextKind.allCases.randomElement(using: &random) ?? .email, box)
            }
            // The person can lock the screen or close the editor at any point of the sweep.
            let isCancelled = Int.random(in: 0...9, using: &random) == 0
            let result = await Task {
                try SensitiveTextScanner.finalRegions(
                    found, within: bounds,
                    afterEntryCheck: { if isCancelled { withUnsafeCurrentTask { $0?.cancel() } } })
            }.result
            guard case .success(let regions) = result else {
                refused += 1
                continue
            }
            covered += 1
            #expect(!isCancelled, "trial \(trial): a cancelled sweep returned \(regions.count) regions")
            for (kind, box) in found {
                let visible = box.intersection(bounds)
                let isCovered = regions.contains {
                    CGRect(x: $0.rect.minX, y: $0.rect.minY, width: $0.rect.width, height: $0.rect.height)
                        .contains(visible)
                }
                #expect(!visible.isEmpty && isCovered, "trial \(trial): \(kind) at \(box) is not covered by \(regions)")
            }
        }
        #expect(covered > 700 && refused > 200, "\(covered) sweeps ended, \(refused) failed")
    }

    @Test("Reading a line takes time in proportion to its length, whatever it repeats")
    func costGrowsWithLength() throws {
        let matcher = try SensitiveTextMatcher.shared.get()
        func cost(_ line: String) -> Double {
            (0..<2).map { _ in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                _ = matcher.matches(in: line, kinds: Self.everyKind)
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
            }.min() ?? 0
        }
        _ = cost("ana@example.com")
        for seed in UInt64(0)..<30 {
            var text = PrivateText(seed: seed)
            let unit = text.repeatedUnit()
            let short = String(repeating: unit, count: max(1, 6_000 / unit.utf16.count))
            let long = String(repeating: unit, count: max(1, 48_000 / unit.utf16.count))
            let (first, second) = (cost(short), cost(long))
            // Eight times the text: three times the proportional cost is noise, eight times is not.
            #expect(
                second < max(first, 1) * 8 * 3,
                "“\(unit)” repeated: \(first) ms for 6,000 units, \(second) ms for 48,000")
        }
    }

    @Test("A line of text lies whole in one tile that shows it large enough to read, on any display")
    func everyLineIsReadWhole() {
        var random = SeededGenerator(seed: 0x711E)
        for trial in 0..<4_000 {
            let claimed = [1, 1.5, 2, 3, 0, -2, .nan, .infinity].randomElement(using: &random) ?? 1
            let density = claimed.isFinite && claimed > 1 ? claimed : 1
            let size = CGSize(
                width: Double.random(in: 40...9_000, using: &random).rounded(),
                height: Double.random(in: 40...6_000, using: &random).rounded())
            let height = Double.random(in: 9...80, using: &random) * density
            let width = min(Double.random(in: 10...1_024, using: &random) * density, size.width)
            guard height <= size.height else { continue }
            let line = CGRect(
                x: Double.random(in: 0...(size.width - width), using: &random),
                y: Double.random(in: 0...(size.height - height), using: &random), width: width, height: height)
            let isRead = TileLayout.standard(pixelsPerPoint: claimed).contains { layout in
                height * layout.scale >= 8.99
                    && tileRects(for: size, layout: layout).contains { $0.insetBy(dx: -0.01, dy: -0.01).contains(line) }
            }
            #expect(isRead, "trial \(trial): \(line) of \(size) at \(claimed) pixels per point")
        }
    }

    @Test("Only a tile where every pixel is the same is skipped")
    func onlyAnEmptyTileIsSkipped() throws {
        var random = SeededGenerator(seed: 0x0E11)
        for trial in 0..<600 {
            let width = Int.random(in: 1...40, using: &random), height = Int.random(in: 1...40, using: &random)
            let gray = UInt8.random(in: 1...254, using: &random)
            var bytes = [UInt8](repeating: gray, count: width * height * 4)
            for alpha in stride(from: 3, to: bytes.count, by: 4) { bytes[alpha] = 255 }
            let whole = CGRect(x: 0, y: 0, width: width, height: height)
            func isSkipped() throws -> Bool? {
                let image = try ChartFixture.image(width: width, height: height, premultipliedRGBA: bytes)
                return SensitiveTextScanner.isUniformCanonicalTile(
                    of: try ImageDecoder.canonicalize(image).image, in: whole)
            }
            #expect(try isSkipped() == true, "trial \(trial)")
            guard width * height > 1 else { continue }
            let faint = Int.random(in: 0..<width * height, using: &random) * 4 + Int.random(in: 0...2, using: &random)
            bytes[faint] += 1
            #expect(try isSkipped() == false, "trial \(trial): byte \(faint) of \(width)×\(height) differs by one")
        }
    }

    @Test("An address on a synthetic screen is masked at any size, place and contrast", VisionRuntime.required)
    func masksDrawnAddresses() async throws {
        var random = SeededGenerator(seed: 0x5C4E)
        let hosts = ["example.com", "example.org", "mail.example.net"]
        for trial in 0..<10 {
            let scale = Int.random(in: 1...2, using: &random)
            let pointSize = Double(Int.random(in: 11...30, using: &random))
            let words = (0..<Int.random(in: 1...5, using: &random)).map { _ in
                ["maria", "department", "carlos", "billing", "region"].randomElement(using: &random) ?? "maria"
            }
            let address = words.joined(separator: ".") + "@" + (hosts.randomElement(using: &random) ?? hosts[0])
            let theme: TextCorpus.Theme = Bool.random(using: &random) ? .light : .dark
            let probe = try #require(
                try SensitiveScreen.renderItem(
                    address, kind: .email, widthPoints: 1200, heightPoints: 120, scale: scale, pointSize: pointSize,
                    x: 0, top: 20
                ).planted.first
            ).rect
            let room = CGFloat(1200 * scale) - probe.maxX - 8
            guard room > 8 else { continue }
            let drawn = try SensitiveScreen.renderItem(
                address, kind: .email, widthPoints: 1200, heightPoints: 120, scale: scale, pointSize: pointSize,
                x: CGFloat.random(in: 8...room, using: &random).rounded(),
                top: CGFloat.random(in: 4...CGFloat(60 * scale), using: &random).rounded(), theme: theme)
            let contrast = Double.random(in: 0.25...1, using: &random)
            let item = try #require(drawn.planted.first).rect
            let regions = try await SensitiveTextScanner().sensitiveRegions(
                in: try Self.faded(drawn.image, to: contrast), pixelsPerPoint: Double(scale),
                languages: [OCRRecognitionTests.english])
            #expect(
                regions.contains {
                    CGRect(x: $0.rect.minX, y: $0.rect.minY, width: $0.rect.width, height: $0.rect.height)
                        .contains(item)
                },
                "trial \(trial): \(address) at \(item), \(pointSize) pt @\(scale)x, contrast \(contrast): \(regions)")
        }
    }

    /// `image` drawn over middle grey at `contrast`.
    private static func faded(_ image: CGImage, to contrast: Double) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(bounds)
        context.setAlpha(contrast)
        context.draw(image, in: bounds)
        return try #require(context.makeImage())
    }
}

/// Invented private items and what can stand next to them. Everything drawn here is an item the
/// scanner promises to mask (`docs/specs`, SensitiveText.swift); nothing is a real address or number.
struct PrivateText {
    struct Item {
        let kind: SensitiveTextKind
        let text: String
    }

    private var random: SeededGenerator

    init(seed: UInt64) { random = SeededGenerator(seed: seed &* 0x9E37_79B9_7F4A_7C15 &+ 1) }

    private mutating func pick<Value>(_ values: [Value]) -> Value { values[Int(random.next() % UInt64(values.count))] }
    private mutating func number(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }
    private mutating func chance(_ percent: Int) -> Bool { number(1...100) <= percent }
    private mutating func digits(_ count: Int) -> String { (0..<count).map { _ in "\(number(0...9))" }.joined() }
    private mutating func characters(_ alphabet: String, _ count: Int) -> String {
        let letters = Array(alphabet)
        return String((0..<count).map { _ in pick(letters) })
    }

    static let latin = "abcdefghijklmnopqrstuvwxyz"
    /// Letters of several scripts, one outside the Basic Multilingual Plane.
    static let letters = latin + "ABCDEFGHJKLMNPQRSTUVWXYZéãçñøßжщ山田𠮷"
    static let misreadEndings = [".c0m", ",com", ".0rg", ".c0m.br"]
    static let separators = [" ", ".", "-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{00A0}"]

    mutating func item() -> Item {
        switch number(0...9) {
        case 0...4: Item(kind: .email, text: address())
        case 5...7: Item(kind: .phone, text: phone())
        case 8: Item(kind: .paymentCard, text: card())
        default: Item(kind: .credential, text: credential())
        }
    }

    private mutating func address() -> String {
        if chance(8) { return "git@example.\(pick(["com", "org", "io"]))" }
        if chance(6) {  // an ending the recognizer misread
            return characters(Self.latin, number(1...9)) + "@" + characters(Self.latin, number(1...9))
                + pick(Self.misreadEndings)
        }
        if chance(2) {  // as long as an address can be, in letters that take two units each
            let labels = (0..<number(1...4)).map { _ in characters(Self.latin, number(20...60)) }
            let name = characters("𠮷", number(30...64)) + "'" + characters("𠮷", number(1...32))
            return name + "@" + labels.joined(separator: ".") + ".com"
        }
        var local = characters(Self.letters, number(1...3))
        for _ in 0..<number(0...5) {
            local +=
                pick(["", "", ".", "_", "+", "-", "%", "'", "’"])
                + characters(Self.letters + "0123456789", number(1...9))
        }
        if chance(10) { local += "." + pick([" ", ""]) + characters(Self.latin, number(2...8)) }
        var host = characters(Self.latin, number(1...12))
        for _ in 0..<number(0...2) {
            host += pick([".", "-"]) + characters(Self.latin + "0123456789", number(1...10))
        }
        let suffix = pick(["com", "org", "io", "com.br", "dev", "museum", characters(Self.latin, number(2...10))])
        return local + "@" + host + "." + suffix
    }

    private mutating func phone() -> String {
        func joined(_ groups: [String], _ separators: [String]) -> String {
            zip(groups.dropFirst(), separators).reduce(groups[0]) { $0 + $1.1 + $1.0 }
        }
        let area = pick(["11", "21", "31", "47", "61", "85"])
        let mixed = (0..<6).map { _ in pick(Self.separators) }
        switch number(0...4) {
        case 0:  // Brazil, mobile or landline, with or without its country code
            let subscriber = chance(60) ? ["9\(digits(4))", digits(4)] : ["3\(digits(3))", digits(4)]
            let code = pick([area, "(\(area))"])
            return joined((chance(40) ? ["+55"] : []) + [code] + subscriber, mixed)
        case 1:  // a Brazilian mobile without its area code, always with a dash
            return "9\(digits(4))\(pick(Array(Self.separators[2...7])))\(digits(4))"
        case 2:  // North America
            let prefix = chance(40) ? "+1" + pick(Self.separators) : ""
            let code = pick(["(415)", "(415) ", "415" + mixed[0], "212" + mixed[0]])
            return prefix + code + "555" + mixed[1] + "01" + digits(2)
        case 3:  // any other country: up to 15 digits in groups of its own
            let country = pick(["351", "44", "33", "49", "971", "7", "86"])
            var groups = ["+" + country], left = number(8...(15 - country.count))
            while left > 0 {
                let next = left < 5 ? left : number(2...min(4, left - 2))
                groups.append(digits(next))
                left -= next
            }
            return joined(groups, mixed)
        default:  // no separators at all
            return (chance(50) ? "+55" : "55") + area + "9" + digits(8)
        }
    }

    private mutating func card() -> String {
        var number = pick(["4", "51", "6011", "3528"])
        number += digits(15 - number.count)
        let sum = number.reversed().enumerated().reduce(0) { sum, digit in
            let value = (digit.element.wholeNumberValue ?? 0) * (digit.offset.isMultiple(of: 2) ? 2 : 1)
            return sum + (value > 9 ? value - 9 : value)
        }
        number += "\((10 - sum % 10) % 10)"
        let separator = pick(["", " ", "-", ".", "\u{2013}"])
        let all = Array(number)
        return stride(from: 0, to: 16, by: 4).map { String(all[$0..<($0 + 4)]) }.joined(separator: separator)
    }

    private mutating func credential() -> String {
        let word = Self.latin + "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        switch number(0...4) {
        case 0: return "AKIA" + characters("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", 16)
        case 1: return pick(["ghp_", "gho_", "ghs_", "github_pat_"]) + characters(word, number(36...80))
        case 2: return pick(["sk_live_", "rk_test_"]) + characters(word, number(16...60))
        case 3: return pick(["xoxb-", "xoxp-"]) + characters(word + "-", number(20...60)) + "a"
        default:
            return "eyJ" + characters(word, number(10...60)) + ".eyJ" + characters(word, number(10...90)) + "."
                + characters(word, number(10...60))
        }
    }

    /// The text far before an item: often nothing, sometimes enough to reach another reading window.
    mutating func lead(for item: Item) -> String {
        guard chance(25) else { return "" }
        let word = pick(["lorem ipsum ", "a ", "𠮷𠮷 ", "né é ", "- . "])
        let units = pick([
            number(10...400), SensitiveTextMatcher.windowLength - number(0...300), number(5_000...20_000),
        ])
        return String(repeating: word, count: units / word.utf16.count + 1)
    }

    /// What touches the item on its left.
    mutating func before(_ item: Item) -> String {
        switch item.kind {
        case .email:
            let near = [
                "", "", " ", "(", "<", "\"", "'", "mailto:", "E-mail:", "😀", "ops!",
                characters(Self.letters, number(1...30)) + ":",
            ]
            // Known limit: a space after a dot is read as part of the address only when the name is short.
            guard !item.text.contains(" ") else { return pick(near) }
            return pick(
                near + [characters(Self.latin, number(60...300)), characters("山田太郎連絡先𠮷", number(60...200))])
        case .phone: return pick(["", "", " ", "Tel: ", "tel:", "(", "/", "😀", "山", "a "])
        case .paymentCard: return pick(["", "", " ", "Card: ", "(", "/", "😀"])
        case .credential: return pick(["", "", " ", "key=", "\"", "(", ": ", "/"])
        }
    }

    /// What touches the item on its right.
    mutating func after(_ item: Item) -> String {
        let common = ["", "", " ", ")", ",", ";", "/", " · ok", "😀", "\"", " " + characters(Self.latin, 5)]
        switch item.kind {
        case .email: return pick(common + [">", "?x=1", ": see", "。", "!", "'"])
        case .phone, .paymentCard: return pick(common + [".", " e ", "山"])
        case .credential: return pick(common + ["\\n", "'", "&b=1"])
        }
    }

    /// The item as a recognizer can hand it over: cut in up to three places, with a neighbour that
    /// may touch it. A cut that leaves a word-sized gap happens only next to "@", a dot or a dash.
    ///
    /// Known limits: a number cut after a dot is not found when a number ends or starts the sentence beside it, a name
    /// written with a space after its dot is not found when it is also cut after a dot, and an ending that was misread
    /// is not found when a word touches it.
    mutating func pieces(of item: Item) -> [(text: String, isGlued: Bool)] {
        let all = Array(item.text)
        var cuts = Set((0..<number(0...3)).compactMap { _ in all.count > 1 ? number(1...(all.count - 1)) : nil })
        cuts = cuts.filter { !all[$0].isWhitespace && !all[$0 - 1].isWhitespace }
        var result: [(text: String, isGlued: Bool)] = []
        var start = 0
        for cut in cuts.sorted() + [all.count] {
            let canGap =
                start > 0 && !(item.kind == .email && item.text.contains(" "))
                && ("@.-".contains(all[start]) || "@.-".contains(all[start - 1]))
            result.append((String(all[start..<cut]), start > 0 && !(canGap && chance(50))))
            start = cut
        }
        let isCutNumber =
            item.kind != .email && zip(result, result.dropFirst()).contains { $0.text.last == "." && !$1.isGlued }
        if chance(40) {
            result.insert((pick(["Nome", "E-mail", "Tel"] + (isCutNumber ? [] : ["1.", "em 2024."])), false), at: 0)
        }
        if chance(40) {
            let isMisread = item.kind == .email && Self.misreadEndings.contains { item.text.hasSuffix($0) }
            result.append((pick(["Copy", "Editar", "·"]), !isMisread && chance(50)))
        } else if chance(40), let last = result.indices.last {
            // The item ends a sentence, and the next one starts with a word or a number.
            result[last].text += "."
            result.append((pick(["depois", "Obrigado"] + (isCutNumber ? [] : ["2024", "3 itens", "10"])), false))
        }
        return result
    }

    /// Something a line can repeat: a few characters that start, continue or almost end an item.
    mutating func repeatedUnit() -> String {
        let parts = [
            "a", "1", "9", "@", ".", "-", "+", " ", "(", ")", "'", "…", "55", "a@a", "eyJ", "sk-", "ghp_", "AKIA",
            "Bearer ", "Tel ", "4111", ".com", "gmail", "山", "𠮷", "٣", "–",
        ]
        return (0..<number(1...4)).map { _ in pick(parts) }.joined()
    }
}
