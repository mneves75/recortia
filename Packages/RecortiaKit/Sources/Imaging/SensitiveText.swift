// Detection of e-mail addresses and phone numbers in captures (FR-06 automatic redaction).
//
// The patterns, the tiled sweep, fragment joining and region merging are adapted from Fosco by
// Gabriel Buzzi, https://github.com/gabrielbuzziv/fosco at commit
// cf6ca8d4f176a5c6628a6ccfdb2c2db0abaa5ba8 (Sources/FoscoCore/TextDetector.swift, TextScanner.swift,
// TileLayout.swift, FragmentRuns.swift), used under the MIT License:
//
// MIT License
//
// Copyright (c) 2026 Gabriel Buzzi Venturi
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and
// associated documentation files (the "Software"), to deal in the Software without restriction,
// including without limitation the rights to use, copy, modify, merge, publish, distribute,
// sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or
// substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT
// NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES
// OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
// CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
//
// Changes from the original: patterns compile once behind a typed error instead of `try!`; the sweep
// is structured concurrency over Recortia's `TextRecognizer` and surfaces recognition failure instead
// of logging it; boxes are outset to whole pixels.

import CoreGraphics
import Darwin
import Domain
import Foundation
import Vision

public enum SensitiveTextKind: String, Sendable, CaseIterable, Hashable {
    case email
    case phone
    case paymentCard
    case credential

    /// Default FR-06 automatic-redaction kinds (e-mail addresses and phone numbers).
    public static let defaultCaptureKinds: Set<SensitiveTextKind> = [.email, .phone]
}

public struct SensitiveTextMatch: Sendable, Equatable {
    public let kind: SensitiveTextKind
    /// UTF-16 range in the matched text (`NSString` units), widened to whole composed characters and
    /// to the whole token the match sits in (see `SensitiveTextMatcher.wholeTokens`).
    public let range: NSRange
}

public enum SensitiveTextError: Error, Equatable, Sendable {
    /// A built-in pattern failed to compile; carries the pattern's name.
    case patternInvalid(String)
    /// A tile of the capture could not be cropped or resampled.
    case tileUnavailable
    /// The asset is no longer in the image store (its editor closed).
    case assetUnavailable
    /// A match's box could not be mapped onto the image. The sweep fails rather than drop the match.
    case regionOutsideImage
    /// The capture needs more tiles than one sweep may read (`SensitiveTextScanner.maximumTiles`).
    case tooManyTiles
    /// A tile or the whole sweep found more candidates than it may keep; the sweep fails closed.
    case tooManyMatches
    /// A matched range could not be mapped onto the recognized text it came from. The sweep fails
    /// rather than drop the match.
    case rangeUnmappable
}

// MARK: - Pattern matcher

/// Finds e-mail addresses and phone numbers in one line of text. Built for OCR output, so it
/// tolerates the damage Vision typically does (a stray space after a dot, a missing separator).
public struct SensitiveTextMatcher: Sendable {
    enum Refinement: Sendable {
        case none
        case rejectGitRemote
        case acceptDamagedDomain
        case trimInternationalNumber
        case dropPhoneLabel
        case validatePaymentCard
        case dropBearerPrefix
    }

    enum PreFilter: Sendable {
        case atEmail
        case lostAtEmail
        case phone
        case phoneHyphen
        case phonePlus
        case paymentCard
        case credentialUnderscore
        case credentialHyphen
        case credentialJWT
        case credentialBearer
        case credentialAWS
    }

    struct Pattern: Sendable {
        let name: String
        let kind: SensitiveTextKind
        let source: String
        let refinement: Refinement
        var preFilter: PreFilter = .phone
        /// Upper bound on a match's length in UTF-16 units, derived from the pattern's repetition
        /// bounds. `windowOverlap` must exceed the largest (checked when the matcher is built).
        var maximumUTF16Length = 0
    }

    private struct Compiled: Sendable {
        let pattern: Pattern
        let regex: NSRegularExpression
    }

    private let compiled: [Compiled]
    private let overlongRunEmails: [Compiled]
    private let digitRuns: Compiled

    /// Compiled once per process; every caller shares it.
    public static let shared = Result { () throws(SensitiveTextError) in try SensitiveTextMatcher() }

    public init() throws(SensitiveTextError) {
        var compiled: [Compiled] = []
        for pattern in Self.patterns { compiled.append(try Self.compile(pattern)) }
        self.compiled = compiled
        var overlong: [Compiled] = []
        for pattern in Self.overlongRunPatterns { overlong.append(try Self.compile(pattern)) }
        overlongRunEmails = overlong
        // A pattern whose longest match outgrows the window overlap could be cut by every window.
        guard Self.longestMatchUTF16 < Self.windowOverlap else { throw .patternInvalid("window-overlap") }
        digitRuns = try Self.compile(Pattern(name: "digit-runs", kind: .phone, source: #"\d+"#, refinement: .none))
    }

    private static func compile(_ pattern: Pattern) throws(SensitiveTextError) -> Compiled {
        do {
            return Compiled(
                pattern: pattern, regex: try NSRegularExpression(pattern: pattern.source, options: [.caseInsensitive]))
        } catch {
            throw .patternInvalid(pattern.name)
        }
    }

    /// Longest text, in UTF-16 units, that one regex call reads. Longer lines are read in windows
    /// that overlap by `windowOverlap`, which exceeds the longest match any pattern can make
    /// (`longestMatchUTF16`; every repetition is bounded), so each match is whole in at least one
    /// window and the work grows linearly with the line.
    static let windowLength = 8192
    static let windowOverlap = 2048
    static let longestMatchUTF16 = patterns.map(\.maximumUTF16Length).max() ?? 0

    /// Linear UTF-8 summary of necessary ASCII markers for each regex family. Any UTF-8 lead byte
    /// `>= 0xC4` (scalar `>= U+0100`, covering all non-ASCII Unicode `Nd` digits) disables the ASCII
    /// digit-count shortcut so ICU `\d` behavior is 100% preserved.
    private struct LineFeatures {
        var hasAt = false
        var hasPlus = false
        var hasHyphen = false
        var hasUnderscore = false
        var hasDot = false
        var hasLostAtTail = false
        var hasJWTMarker = false
        var hasAWSMarker = false
        var hasBearerMarker = false
        var asciiDigits = 0
        var hasHighUnicode = false

        init(scanning text: String) {
            let scanned: Bool? = text.utf8.withContiguousStorageIfAvailable { buf in
                unsafe self.scan(buf)
                return true
            }
            if scanned == nil {
                let bytes = Array(text.utf8)
                bytes.withUnsafeBufferPointer { buf in
                    unsafe self.scan(buf)
                }
            }
        }

        private mutating func scan(_ buf: UnsafeBufferPointer<UInt8>) {
            let count = buf.count
            guard let ptr = buf.baseAddress else { return }
            var i = 0
            while i < count {
                let b = unsafe ptr[i]
                switch b {
                case 0x40: hasAt = true
                case 0x2B: hasPlus = true
                case 0x2D: hasHyphen = true
                case 0x5F: hasUnderscore = true
                case 0x30...0x39: asciiDigits += 1
                case 0xC4...: hasHighUnicode = true
                case 0x2E:
                    hasDot = true
                    unsafe scanLostAtTail(at: i, ptr: ptr, count: count)
                case 0x65:
                    if !hasJWTMarker, i + 2 < count, unsafe ptr[i + 1] == 0x79, unsafe ptr[i + 2] == 0x4A {
                        hasJWTMarker = true
                    }
                case 0x41:
                    unsafe scanAWSMarker(at: i, ptr: ptr, count: count)
                case 0x42, 0x62:
                    unsafe scanBearerMarker(at: i, ptr: ptr, count: count)
                default:
                    break
                }
                i += 1
            }
        }

        @inline(__always)
        private mutating func scanLostAtTail(at i: Int, ptr: UnsafePointer<UInt8>, count: Int) {
            guard !hasLostAtTail, i + 2 < count else { return }
            let b1 = unsafe ptr[i + 1] | 0x20
            let b2 = unsafe ptr[i + 2] | 0x20
            if b1 == 0x6D && b2 == 0x65 {
                hasLostAtTail = true
            } else if i + 3 < count, b1 == 0x63 && b2 == 0x6F, (unsafe ptr[i + 3] | 0x20) == 0x6D {
                hasLostAtTail = true
            }
        }

        @inline(__always)
        private mutating func scanAWSMarker(at i: Int, ptr: UnsafePointer<UInt8>, count: Int) {
            guard !hasAWSMarker, i + 3 < count else { return }
            let b1 = unsafe ptr[i + 1]
            if b1 == 0x4B || b1 == 0x53 || b1 == 0x47 || b1 == 0x49 || b1 == 0x52 || b1 == 0x4E {
                hasAWSMarker = true
            }
        }

        @inline(__always)
        private mutating func scanBearerMarker(at i: Int, ptr: UnsafePointer<UInt8>, count: Int) {
            guard !hasBearerMarker, i + 5 < count else { return }
            let b1 = unsafe ptr[i + 1] | 0x20
            let b2 = unsafe ptr[i + 2] | 0x20
            let b3 = unsafe ptr[i + 3] | 0x20
            let b4 = unsafe ptr[i + 4] | 0x20
            let b5 = unsafe ptr[i + 5] | 0x20
            if b1 == 0x65 && b2 == 0x61 && b3 == 0x72 && b4 == 0x65 && b5 == 0x72 {
                hasBearerMarker = true
            }
        }

        @inline(__always)
        func hasAnyCandidate(for kinds: Set<SensitiveTextKind>) -> Bool {
            if kinds.contains(.email), hasAt || hasLostAtTail { return true }
            if kinds.contains(.phone), hasHighUnicode || asciiDigits >= 8 { return true }
            if kinds.contains(.paymentCard), asciiDigits >= 13 { return true }
            if kinds.contains(.credential),
                hasUnderscore || hasHyphen || (hasJWTMarker && hasDot) || hasBearerMarker || hasAWSMarker
            {
                return true
            }
            return false
        }

        @inline(__always)
        func allows(_ filter: PreFilter) -> Bool {
            switch filter {
            case .atEmail: return hasAt
            case .lostAtEmail: return hasLostAtTail
            case .phone: return hasHighUnicode || asciiDigits >= 8
            case .phoneHyphen: return (hasHyphen || hasHighUnicode) && (hasHighUnicode || asciiDigits >= 8)
            case .phonePlus: return hasPlus && (hasHighUnicode || asciiDigits >= 8)
            case .paymentCard: return asciiDigits >= 13
            case .credentialUnderscore: return hasUnderscore
            case .credentialHyphen: return hasHyphen
            case .credentialJWT: return hasJWTMarker && hasDot
            case .credentialBearer: return hasBearerMarker
            case .credentialAWS: return hasAWSMarker
            }
        }
    }

    public func matches(
        in text: String, kinds: Set<SensitiveTextKind> = SensitiveTextKind.defaultCaptureKinds
    ) -> [SensitiveTextMatch] {
        guard !kinds.isEmpty, !text.isEmpty else { return [] }
        let features = LineFeatures(scanning: text)
        guard features.hasAnyCandidate(for: kinds) else { return [] }
        let wantEmailAt = kinds.contains(.email) && features.hasAt
        let source = text as NSString
        let bridged = source as String
        var found: [(kind: SensitiveTextKind, range: NSRange)] = []
        for start in stride(
            from: 0, to: max(source.length - Self.windowOverlap, 1), by: Self.windowLength - Self.windowOverlap)
        {
            let window = NSRange(location: start, length: min(Self.windowLength, source.length - start))
            for detector in compiled
            where kinds.contains(detector.pattern.kind) && features.allows(detector.pattern.preFilter) {
                // Transparent bounds let the edge look-arounds see past the window, so a window never
                // starts a match inside a longer number or ends one inside a longer domain.
                for result in detector.regex.matches(
                    in: bridged, options: [.withTransparentBounds, .withoutAnchoringBounds], range: window)
                {
                    guard let range = refine(detector.pattern.refinement, source, result.range) else { continue }
                    found.append((detector.pattern.kind, range))
                }
            }
        }
        if wantEmailAt { found += overlongRunMatches(in: source, bridged) }
        guard !found.isEmpty else { return [] }
        let widened = Self.wholeTokens(found, in: source).map {
            (kind: $0.kind, range: source.rangeOfComposedCharacterSequences(for: $0.range))
        }
        return Self.mergeOverlapping(widened).map { SensitiveTextMatch(kind: $0.kind, range: $0.range) }
    }

    /// Once a pattern matches, the mask covers the whole token the match sits in, so no visible
    /// prefix or suffix is left (`ops!night@…`, a glued run, a domain longer than the pattern's
    /// bounds): for an address, the maximal run of non-whitespace around it; for a number, every
    /// adjacent digit group joined by one separator. Over-coverage is accepted. Matches are visited
    /// in order and a scan never re-reads what the previous expansion of its kind covered, so the
    /// work stays linear in the line.
    static func wholeTokens(
        _ items: [(kind: SensitiveTextKind, range: NSRange)], in source: NSString
    ) -> [(kind: SensitiveTextKind, range: NSRange)] {
        var covered: [SensitiveTextKind: Int] = [:]
        var result: [(kind: SensitiveTextKind, range: NSRange)] = []
        for item in items.sorted(by: { $0.range.location < $1.range.location }) {
            let floor = covered[item.kind] ?? 0
            guard NSMaxRange(item.range) > floor else { continue }  // inside the previous token
            var start = max(item.range.location, floor)
            var end = NSMaxRange(item.range)
            switch item.kind {
            case .email, .credential:
                while start > floor, !isWhitespace(source.character(at: start - 1)) { start -= 1 }
                while end < source.length, !isWhitespace(source.character(at: end)) { end += 1 }
            case .phone, .paymentCard:
                start = digitGroupsStart(before: start, floor: floor, in: source)
                end = digitGroupsEnd(after: end, in: source)
            }
            covered[item.kind] = end
            result.append((item.kind, NSRange(location: start, length: end - start)))
        }
        return result
    }

    private static func isWhitespace(_ unit: unichar) -> Bool {
        Unicode.Scalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
    }

    private static func isDigit(_ unit: unichar) -> Bool { (0x30...0x39).contains(unit) }

    /// One separator between digit groups, as in the patterns' `sep`.
    private static func isGroupSeparator(_ unit: unichar) -> Bool {
        isWhitespace(unit) || [0x2E, 0x2D, 0x2010, 0x2011, 0x2012, 0x2013, 0x2014].contains(unit)
    }

    /// Extends `end` over ")" and over each following "<separator>[(]digits[)]" group.
    private static func digitGroupsEnd(after end: Int, in source: NSString) -> Int {
        var end = end
        func skipDigits(_ index: inout Int) {
            while index < source.length, isDigit(source.character(at: index)) { index += 1 }
        }
        skipDigits(&end)
        if end < source.length, source.character(at: end) == 0x29 { end += 1 }
        while end + 1 < source.length, isGroupSeparator(source.character(at: end)) {
            var next = end + 1
            if source.character(at: next) == 0x28 { next += 1 }
            guard next < source.length, isDigit(source.character(at: next)) else { break }
            skipDigits(&next)
            if next < source.length, source.character(at: next) == 0x29 { next += 1 }
            end = next
        }
        return end
    }

    /// Extends `start` back over "(" or "+" and over each preceding "[(]digits[)]<separator>" group,
    /// never below `floor`.
    private static func digitGroupsStart(before start: Int, floor: Int, in source: NSString) -> Int {
        var start = start
        func skipDigits(_ index: inout Int) {
            while index > floor, isDigit(source.character(at: index - 1)) { index -= 1 }
        }
        func skipOpening(_ index: inout Int) {
            if index > floor, [0x28, 0x2B].contains(source.character(at: index - 1)) { index -= 1 }
        }
        skipDigits(&start)
        skipOpening(&start)
        while start - 1 > floor, isGroupSeparator(source.character(at: start - 1)) {
            var previous = start - 1
            if source.character(at: previous - 1) == 0x29 { previous -= 1 }
            guard previous > floor, isDigit(source.character(at: previous - 1)) else { break }
            skipDigits(&previous)
            skipOpening(&previous)
            start = previous
        }
        return start
    }

    /// The e-mail patterns start only where a run of local characters starts (`localStart`), so an
    /// "@" after a longer run than a local part holds (a glued prefix, a CJK or Thai line without
    /// spaces) starts no match there. For each such "@", match again from `localRun` characters
    /// before it: the mask can be wider than the address, never narrower. Each "@" costs one bounded
    /// backward walk and one anchored match, so the work stays linear in the line.
    private func overlongRunMatches(
        in source: NSString, _ bridged: String
    ) -> [(kind: SensitiveTextKind, range: NSRange)] {
        var found: [(kind: SensitiveTextKind, range: NSRange)] = []
        var searchFrom = 0
        while searchFrom < source.length {
            let at = source.range(
                of: "@", options: .literal, range: NSRange(location: searchFrom, length: source.length - searchFrom)
            ).location
            guard at != NSNotFound else { break }
            searchFrom = at + 1
            var start = at
            var count = 0
            while count < Self.localRun, let previous = Self.scalar(before: start, in: source),
                Self.continuesLocalRun(previous.scalar)
            {
                start -= previous.width
                count += 1
            }
            guard count == Self.localRun, let previous = Self.scalar(before: start, in: source),
                Self.continuesLocalRun(previous.scalar)
            else { continue }
            let end = min(source.length, at + 1 + Self.domainUnits)
            for detector in overlongRunEmails {
                guard
                    let result = detector.regex.firstMatch(
                        in: bridged, options: [.anchored, .withTransparentBounds, .withoutAnchoringBounds],
                        range: NSRange(location: start, length: end - start)),
                    let range = refine(detector.pattern.refinement, source, result.range)
                else { continue }
                found.append((.email, range))
            }
        }
        return found
    }

    /// The scalar that ends just before UTF-16 offset `index`, and its width in units.
    private static func scalar(before index: Int, in source: NSString) -> (scalar: Unicode.Scalar, width: Int)? {
        guard index > 0 else { return nil }
        let unit = source.character(at: index - 1)
        if UTF16.isTrailSurrogate(unit), index >= 2 {
            let lead = source.character(at: index - 2)
            if UTF16.isLeadSurrogate(lead),
                let scalar = Unicode.Scalar(0x10000 + ((UInt32(lead) - 0xD800) << 10) + (UInt32(unit) - 0xDC00))
            {
                return (scalar, 2)
            }
        }
        return Unicode.Scalar(unit).map { ($0, 1) }
    }

    /// `localChars` plus apostrophes, as scalars.
    private static func continuesLocalRun(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .nonspacingMark,
            .spacingMark, .enclosingMark:
            return true
        default:
            return ("0"..."9").contains(scalar) || "._%+-…'’".unicodeScalars.contains(scalar)
        }
    }

    private func refine(_ refinement: Refinement, _ source: NSString, _ range: NSRange) -> NSRange? {
        switch refinement {
        case .none: return range
        case .rejectGitRemote: return Self.rejectGitRemote(source, range)
        case .acceptDamagedDomain: return Self.acceptDamagedDomain(source, range)
        case .trimInternationalNumber: return trimInternationalNumber(source, range)
        case .dropPhoneLabel: return Self.dropPhoneLabel(source, range)
        case .validatePaymentCard: return Self.validatePaymentCard(source, range)
        case .dropBearerPrefix: return Self.dropBearerPrefix(source, range)
        }
    }

    // MARK: Patterns

    /// Letters of any script are allowed, so "joão@…" is not cut to "o@…" (RFC 6531).
    private static let localChars = #"[\p{L}\p{M}0-9._%+\-…]"#
    /// At most 64 characters plus two apostrophe-joined parts ("o'brien", RFC 5322 atext); an
    /// apostrophe never starts or ends it, so quoting with ' leaves the quote unmasked.
    ///
    /// Every pattern that starts with it starts only where a run of local characters starts
    /// (`localStart`), so a line is not retried at every character of a long run. A run longer than
    /// RFC 5321's 64 characters before the "@" is therefore not taken for an address.
    private static let localPart =
        #"\#(localChars){1,\#(localRun)}(?:['’]\#(localChars){1,\#(apostropheRun)}){0,\#(apostrophes)}"#
    private static let localStart = #"(?<!\#(localChars))"#

    // Repetition bounds, shared by the patterns and by their UTF-16 length bounds.
    static let localRun = 64
    private static let apostropheRun = 32
    private static let apostrophes = 2
    private static let labelLength = 63
    private static let labels = 8
    private static let topLevelLength = 24
    private static let looseDomainLength = 253
    /// A local character can lie outside the BMP (two UTF-16 units); an apostrophe is one.
    private static let localPartUnits = 2 * (localRun + apostrophes * apostropheRun) + apostrophes
    /// Domain characters are ASCII; a label and its ". " separator take at most labelLength + 2.
    private static let domainUnits = max(labels * (labelLength + 2) + topLevelLength, looseDomainLength + 3)
    private static let emailTail = #"@(?:\#(fullDomain)|\#(truncatedDomain))"#
    private static let damagedTail =
        #"@[a-z][a-z0-9.\-]{0,\#(looseDomainLength)}[.,\-][a-z0-9]{2,5}(?![a-z0-9\-])"#
    /// Suffixes accepted after an OCR-inserted space ("gmail. com"). Lowercase only, and no suffix
    /// that doubles as a word ("me", "us"), so "x@exemplo.com. Me liga" keeps its next sentence.
    private static let spacedSuffix = #"(?-i:com|net|org|br|io|dev|app|edu|gov)(?![a-z0-9\-])"#
    private static let fullDomain =
        #"(?:[a-z0-9\-]{1,\#(labelLength)}(?:\.\s(?=\#(spacedSuffix))|\.)){1,\#(labels)}[a-z]{2,\#(topLevelLength)}(?![a-z0-9\-])"#
    /// Domain cut off by the UI: "maria@gm…".
    private static let truncatedDomain = #"[a-z0-9.\-]{0,\#(looseDomainLength)}(?:…|\.{3})"#
    private static let mailProviders = "gmail|hotmail|outlook|yahoo|icloud|live|uol|bol|terra|proton(?:mail)?"
    /// One separator between digit groups (space, dot, any hyphen or dash).
    private static let sep = #"[\s.\-‐-—]"#
    /// Do not start inside a longer number, an id (#123…) or a decimal.
    private static let leftEdge = #"(?<![\d#.,+\-])"#
    /// Do not stop inside a longer number or a decimal.
    private static let rightEdge = #"(?!\d)(?![.,\-]\d)"#
    /// A word that announces a phone number, then up to two spaces. Matched as part of the pattern,
    /// not as a look-behind, so most positions fail on their first character; `dropPhoneLabel`
    /// then trims it from the match.
    private static let phoneLabel =
        #"\b(?:phone|tel|telephone|mobile|cell|call|fax|whatsapp|whats|telefone|fone|celular|cel|ligue)[.:]?\s{1,2}"#
    /// Brazilian area codes (DDD) in use.
    private static let areaCode = "(?:1[1-9]|2[12478]|3[1-578]|4[1-9]|5[1345]|6[1-9]|7[134579]|8[1-9]|9[1-9])"

    static let patterns: [Pattern] = [
        // name@domain.tld, with an optional OCR space after a dot in the local part.
        Pattern(
            name: "email", kind: .email,
            source: #"\#(localStart)(?:\#(localPart)\.\s)?\#(localPart)\#(emailTail)"#,
            refinement: .rejectGitRemote, preFilter: .atEmail,
            maximumUTF16Length: 2 * localPartUnits + 2 + 1 + domainUnits),
        // Top-level domain damaged by OCR: "x@startup-io", "x@startup.1o", "x@gmail,corn".
        Pattern(
            name: "email-damaged-domain", kind: .email,
            source: #"\#(localStart)\#(localPart)\#(damagedTail)"#,
            refinement: .acceptDamagedDomain, preFilter: .atEmail,
            maximumUTF16Length: localPartUnits + looseDomainLength + 8),
        // "@" misread as a letter in front of a well-known mail provider ("anadgmail.com").
        Pattern(
            name: "email-lost-at", kind: .email,
            source:
                #"(?<![a-z0-9._%+\-])[a-z0-9._%+\-]{2,64}(?<![.@])(?:\#(mailProviders))\.(?:com|me)(?:\.br)?(?![a-z0-9\-])"#,
            refinement: .none, preFilter: .lostAtEmail, maximumUTF16Length: 2 * (64 + 10 + 7)),
        // Brazil: optional +55, area code, then mobile (9 + 8 digits) or landline (8 digits).
        Pattern(
            name: "phone-br", kind: .phone,
            source:
                #"\#(leftEdge)(?:\+?55\#(sep)?)?\(?0?\#(areaCode)\)?\#(sep)?(?:9\#(sep)?\d{4}|[2-8]\d{3})\#(sep)?\d{4}\#(rightEdge)"#,
            refinement: .none, preFilter: .phone, maximumUTF16Length: 2 * 21),
        // Brazilian mobile without area code: 90765-4321, with any dash.
        Pattern(
            name: "phone-br-local", kind: .phone, source: #"\#(leftEdge)9\#(sep)?\d{4}[\-‐-—]\d{4}\#(rightEdge)"#,
            refinement: .none, preFilter: .phoneHyphen, maximumUTF16Length: 2 * 11),
        // North America: (415) 555-0132, 415-555-0199, +1 415 555 0199.
        Pattern(
            name: "phone-nanp", kind: .phone,
            source:
                #"\#(leftEdge)(?:\+?1\#(sep)?)?(?:\([2-9]\d{2}\)\s?|[2-9]\d{2}\#(sep))\d{3}\#(sep)\d{4}\#(rightEdge)"#,
            refinement: .none, preFilter: .phone, maximumUTF16Length: 2 * 17),
        // A digit run with no separators, or a Brazilian number without its area code, only right after
        // a word that announces a phone ("Phone: 2025550100", "Celular: 987654321", "Tel 4004-5566").
        // Elsewhere such runs are IDs, timestamps and amounts.
        Pattern(
            name: "phone-labelled", kind: .phone,
            source:
                #"\#(phoneLabel)(?:[2-9]\d{9}|9\#(sep)?\d{4}\#(sep)?\d{4}|[2-5]\d{3}\#(sep)?\d{4})\#(rightEdge)"#,
            refinement: .dropPhoneLabel, preFilter: .phone, maximumUTF16Length: 2 * 11 + 12),
        // Any other number written with a country code: +351 912 345 678.
        Pattern(
            name: "phone-international", kind: .phone, source: #"(?<![\d#])\+\d{1,3}(?:\#(sep)?\(?\d{1,12}\)?){1,8}"#,
            refinement: .trimInternationalNumber, preFilter: .phonePlus, maximumUTF16Length: 2 * (1 + 3 + 8 * 15)),
        // Payment cards (13-19 digits, optionally grouped by spaces/hyphens/dots), Luhn + issuer prefix validated.
        Pattern(
            name: "payment-card", kind: .paymentCard,
            source: #"(?<![\d#.,+\-])(?:\d[\s.\-‐-—]?){12,18}\d\#(rightEdge)"#,
            refinement: .validatePaymentCard, preFilter: .paymentCard, maximumUTF16Length: 40),
        // High-confidence API keys, cloud access keys, and tokens (strictly bounded < windowOverlap).
        // A key has a fixed length and no end: a label that touches it on screen reads as its next letters.
        Pattern(
            name: "credential-aws", kind: .credential,
            source: #"(?<![A-Za-z0-9])(?-i:(?:AKIA|ASIA|AGPA|AIDA|AROA|AIPA|ANPA|ANVA)[A-Z0-9]{16})"#,
            refinement: .none, preFilter: .credentialAWS, maximumUTF16Length: 20),
        Pattern(
            name: "credential-github", kind: .credential,
            source:
                #"(?<![A-Za-z0-9_])(?-i:(?:gh[pousr]_[A-Za-z0-9_]{30,255}|github_pat_[A-Za-z0-9_]{22,255}))(?![A-Za-z0-9_])"#,
            refinement: .none, preFilter: .credentialUnderscore, maximumUTF16Length: 270),
        Pattern(
            name: "credential-stripe", kind: .credential,
            source: #"(?<![A-Za-z0-9_])(?-i:[srp]k_(?:live|test)_[A-Za-z0-9]{16,128})(?![A-Za-z0-9_])"#,
            refinement: .none, preFilter: .credentialUnderscore, maximumUTF16Length: 140),
        Pattern(
            name: "credential-slack", kind: .credential,
            source: #"(?<![A-Za-z0-9\-])(?-i:xox[baprs]-[A-Za-z0-9\-]{10,128})(?![A-Za-z0-9\-])"#,
            refinement: .none, preFilter: .credentialHyphen, maximumUTF16Length: 140),
        Pattern(
            name: "credential-sk-api", kind: .credential,
            source: #"(?<![A-Za-z0-9_\-])(?-i:sk-(?:proj|ant|live|svcacct)-[A-Za-z0-9_\-]{20,200})(?![A-Za-z0-9_\-])"#,
            refinement: .none, preFilter: .credentialHyphen, maximumUTF16Length: 220),
        Pattern(
            name: "credential-jwt", kind: .credential,
            source:
                #"(?<![A-Za-z0-9_\-])(?-i:eyJ[A-Za-z0-9_\-]{8,256}\.eyJ[A-Za-z0-9_\-]{8,512}\.[A-Za-z0-9_\-]{8,256})(?![A-Za-z0-9_\-])"#,
            refinement: .none, preFilter: .credentialJWT, maximumUTF16Length: 1040),
        Pattern(
            name: "credential-bearer", kind: .credential,
            source: #"\bBearer[ \t]{1,2}[A-Za-z0-9._~+/=\-]{20,256}(?![A-Za-z0-9._~+/=\-])"#,
            refinement: .dropBearerPrefix, preFilter: .credentialBearer, maximumUTF16Length: 270),
    ]

    /// The e-mail forms without `localStart`, applied by `overlongRunMatches` only; a leading
    /// apostrophe is allowed because the backward walk can stop right after one.
    static let overlongRunPatterns: [Pattern] = [
        Pattern(
            name: "email-overlong-run", kind: .email, source: #"['’]?\#(localPart)\#(emailTail)"#,
            refinement: .rejectGitRemote),
        Pattern(
            name: "email-damaged-overlong-run", kind: .email, source: #"['’]?\#(localPart)\#(damagedTail)"#,
            refinement: .acceptDamagedDomain),
    ]

    /// "git@github.com:org/repo.git" is an SSH remote, not an address: "git@" followed by the host,
    /// a colon and a path. "git@example.com" alone, or before ": text", is a mailbox.
    private static func rejectGitRemote(_ source: NSString, _ range: NSRange) -> NSRange? {
        let colon = NSMaxRange(range)
        guard source.substring(with: range).lowercased().hasPrefix("git@"), colon + 1 < source.length,
            source.character(at: colon) == UInt16(UInt8(ascii: ":")),
            let next = Unicode.Scalar(source.character(at: colon + 1)),
            !CharacterSet.whitespacesAndNewlines.contains(next)
        else { return range }
        return nil
    }

    /// Keeps the number of a "phone-labelled" match: from its first digit.
    private static func dropPhoneLabel(_ source: NSString, _ range: NSRange) -> NSRange? {
        let digit = source.rangeOfCharacter(from: .decimalDigits, options: [], range: range)
        guard digit.location != NSNotFound else { return nil }
        return NSRange(location: digit.location, length: NSMaxRange(range) - digit.location)
    }

    /// Validates a 13-19 digit candidate with the Luhn checksum and plausible card-issuer IIN
    /// prefixes (Visa, Mastercard, Amex, Discover, JCB, UnionPay, Diners) so random IDs never match.
    static func validatePaymentCard(_ source: NSString, _ range: NSRange) -> NSRange? {
        let raw = source.substring(with: range)
        var digits: [Int] = []
        digits.reserveCapacity(19)
        for byte in raw.utf8 where byte >= 0x30 && byte <= 0x39 {
            digits.append(Int(byte - 0x30))
        }
        guard (13...19).contains(digits.count) else { return nil }
        guard hasPlausibleCardPrefix(digits), passesLuhn(digits) else { return nil }
        return range
    }

    private static func hasPlausibleCardPrefix(_ digits: [Int]) -> Bool {
        let d0 = digits[0]
        let p2 = d0 * 10 + digits[1]
        let p4 = p2 * 100 + digits[2] * 10 + digits[3]
        if d0 == 4 { return digits.count == 13 || digits.count == 16 || digits.count == 19 }  // Visa
        if (51...55).contains(p2) || (2221...2720).contains(p4) { return digits.count == 16 }  // Mastercard
        if p2 == 34 || p2 == 37 { return digits.count == 15 }  // Amex
        if p4 == 6011 || p2 == 65 || (644...649).contains(p4 / 10) { return digits.count == 16 || digits.count == 19 }
        if (3528...3589).contains(p4) { return (16...19).contains(digits.count) }  // JCB
        if p2 == 62 { return (16...19).contains(digits.count) }  // UnionPay
        if p2 == 36 || p2 == 38 || (300...305).contains(p4 / 10) { return digits.count == 14 }  // Diners
        return false
    }

    private static func passesLuhn(_ digits: [Int]) -> Bool {
        var sum = 0
        var shouldDouble = false
        for digit in digits.reversed() {
            var value = digit
            if shouldDouble {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            shouldDouble.toggle()
        }
        return sum % 10 == 0
    }

    /// Masks the token itself in `Bearer <token>` while keeping the `Bearer` header keyword visible.
    private static func dropBearerPrefix(_ source: NSString, _ range: NSRange) -> NSRange? {
        let ws = source.rangeOfCharacter(from: .whitespaces, options: [], range: range)
        guard ws.location != NSNotFound else { return nil }
        var start = NSMaxRange(ws)
        let end = NSMaxRange(range)
        while start < end, isWhitespace(source.character(at: start)) { start += 1 }
        guard end - start >= 20 else { return nil }
        return NSRange(location: start, length: end - start)
    }

    /// Accepts "name@domain<sep><suffix>" when the suffix is a known one once the usual OCR
    /// confusions (0/o, 1/i, rn/m) are undone. A hyphen stands in for the dot only before suffixes
    /// that are rare as the last word of a host name, so "deploy@api-dev" is left alone.
    private static func acceptDamagedDomain(_ source: NSString, _ range: NSRange) -> NSRange? {
        let text = source.substring(with: range).lowercased()
        guard rejectGitRemote(source, range) != nil, let separator = text.lastIndex(where: { ".,-".contains($0) })
        else { return nil }
        let suffix = text[text.index(after: separator)...]
            .replacingOccurrences(of: "0", with: "o")
            .replacingOccurrences(of: "1", with: "i")
            .replacingOccurrences(of: "rn", with: "m")
        let known = text[separator] == "-" ? hyphenatedSuffixes : domainSuffixes
        return known.contains(suffix) ? range : nil
    }

    private static let hyphenatedSuffixes: Set<String> = ["com", "br", "net", "org", "io"]
    private static let domainSuffixes: Set<String> = hyphenatedSuffixes.union([
        "dev", "app", "co", "me", "ai", "edu", "gov", "info", "tech", "biz", "xyz", "site", "store", "cloud",
        "online", "adv", "med", "eng", "agr", "ind", "art", "pt", "us", "uk", "es", "fr", "de", "it", "ca", "au",
        "ar", "mx", "cl",
    ])

    /// A "+" candidate can run into the next numeric column ("+44 20 7946 0958 2026-1126"). Keep
    /// whole digit groups while the number stays within its plan's length: 11 digits after "+1 "
    /// (NANP), 13 after "+55 " (Brazil), E.164's 15 otherwise. Reject what cannot be a phone.
    private func trimInternationalNumber(_ source: NSString, _ range: NSRange) -> NSRange? {
        let candidate = source.substring(with: range) as NSString
        let whole = NSRange(location: 0, length: candidate.length)
        let groups = digitRuns.regex.matches(in: candidate as String, range: whole).map(\.range)
        let countryCode = groups.first.map { candidate.substring(with: $0) }
        let limit = countryCode == "1" ? 11 : countryCode == "55" ? 13 : 15
        var digitCount = 0
        var end = 0
        for group in groups {
            guard digitCount + group.length <= limit else { break }
            digitCount += group.length
            end = NSMaxRange(group)
        }
        guard (8...15).contains(digitCount) else { return nil }
        if end < candidate.length, candidate.character(at: end) == UInt16(UInt8(ascii: ")")) { end += 1 }
        return NSRange(location: range.location, length: end)
    }

    /// Collapses overlapping matches into one, keeping the kind of the longest.
    private static func mergeOverlapping(
        _ items: [(kind: SensitiveTextKind, range: NSRange)]
    ) -> [(kind: SensitiveTextKind, range: NSRange)] {
        var merged: [(kind: SensitiveTextKind, range: NSRange, longest: Int)] = []
        // A total order, so the result never depends on pattern or window order.
        let ordered = items.sorted {
            ($0.range.location, -$0.range.length, $0.kind.rawValue) < (
                $1.range.location, -$1.range.length, $1.kind.rawValue
            )
        }
        for item in ordered {
            guard let last = merged.last, item.range.location < NSMaxRange(last.range) else {
                merged.append((item.kind, item.range, item.range.length))
                continue
            }
            let isLonger = item.range.length > last.longest
            merged[merged.count - 1] = (
                isLonger ? item.kind : last.kind, NSUnionRange(last.range, item.range),
                max(last.longest, item.range.length)
            )
        }
        return merged.map { ($0.kind, $0.range) }
    }
}

// MARK: - Sweep

/// A detected item and the whole-pixel rectangle that covers it, top-left origin.
public struct SensitiveRegion: Sendable, Equatable {
    public let kind: SensitiveTextKind
    public let rect: Rect<SourcePixelSpace>
}

/// Locates e-mail addresses and phone numbers in a capture by reading it tile by tile.
public struct SensitiveTextScanner: Sendable {
    let recognizer = TextRecognizer()
    /// Vision parallelizes inside one request, so more tiles at once buys little and costs memory.
    static let concurrentTiles = 3
    /// Each side of a found box grows by this fraction of its height (at least one pixel), because
    /// Vision's boxes hug the ink and anti-aliasing and descenders sit just outside them.
    static let outsetFraction = 0.15

    /// Side of a fine-sweep tile in resampled pixels (1024-px fine tiles, decisions.md 2026-11-20).
    let fineTileSide: CGFloat

    public init() { fineTileSide = 1024 }

    /// Regions of the stored asset `id` that show e-mail addresses or phone numbers. The pixels
    /// are read here, inside Imaging, and never leave it. Throws `assetUnavailable` when the store
    /// no longer holds the asset, and otherwise as `sensitiveRegions(in:pixelsPerPoint:languages:kinds:)`
    /// does.
    @concurrent
    public func sensitiveRegions(
        of id: AssetID, in store: ImageStore, pixelsPerPoint: Double, languages: [Locale.Language]
    ) async throws -> [SensitiveRegion] {
        guard let image = await store.images(for: [id])[id] else { throw SensitiveTextError.assetUnavailable }
        return try await sensitiveRegions(in: image, pixelsPerPoint: pixelsPerPoint, languages: languages)
    }

    /// Regions of `image` that show e-mail addresses or phone numbers. `pixelsPerPoint` is the
    /// capture's backing scale. Throws `CancellationError` when cancelled and a recognition error
    /// when any tile cannot be read, so a caller never takes a partial sweep for a complete one.
    /// `tileStarted` runs as each tile's scan begins, for the cancellation test.
    @concurrent
    func sensitiveRegions(
        in image: CGImage, pixelsPerPoint: Double, languages: [Locale.Language],
        kinds: Set<SensitiveTextKind> = SensitiveTextKind.defaultCaptureKinds,
        tileStarted: @escaping @Sendable () -> Void = {}
    ) async throws -> [SensitiveRegion] {
        try Task.checkCancellation()
        guard !kinds.isEmpty else { return [] }
        let matcher = try SensitiveTextMatcher.shared.get()
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let jobs = try Self.tileJobs(for: bounds.size, pixelsPerPoint: pixelsPerPoint, fineTileSide: fineTileSide)
        let recognizer = self.recognizer
        _ = try recognizer.resolveLanguages(languages)
        let imageIsOpaqueCanonical = Self.isCanonicalOpaqueSRGB(image)
        let found = try await Self.scanTiles(jobs, concurrency: Self.concurrentTiles) { job in
            tileStarted()
            return try await Self.scanTile(
                of: image, sourceRect: job.rect, layout: job.layout, kinds: kinds, languages: languages,
                matcher: matcher, recognizer: recognizer, imageIsOpaqueCanonical: imageIsOpaqueCanonical)
        }
        return try Self.finalRegions(found, within: bounds)
    }

    /// Runs `scan` over `jobs`, at most `concurrency` at a time, and collects the matches (or, for
    /// the text-line sweep, the line boxes). Once the sweep is cancelled no further job starts, even
    /// when the running ones return normally; the caller's final step then throws `CancellationError`.
    static func scanTiles<Job: Sendable, Item: Sendable>(
        _ jobs: [Job], concurrency: Int, scan: @escaping @Sendable (Job) async throws -> [Item]
    ) async throws -> [Item] {
        try await withThrowingTaskGroup(of: [Item].self) { group in
            var next = 0
            var collected: [Item] = []
            func enqueue() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                _ = group.addTaskUnlessCancelled { try await scan(job) }
            }
            for _ in 0..<concurrency { enqueue() }
            while let tile = try await group.next() {
                collected.append(contentsOf: tile)
                // Throwing here cancels the tiles still in flight.
                guard collected.count <= Self.maximumMatches else { throw SensitiveTextError.tooManyMatches }
                enqueue()
            }
            return collected
        }
    }

    /// Budgets that keep one sweep's work and memory bounded. Exceeding one fails the sweep with a
    /// typed error; nothing is dropped. An admitted capture (40 MP) needs about 400 tiles.
    static let maximumTiles = 1024
    static let maximumObservationsPerTile = 2048
    static let maximumMatchesPerTile = 512
    static let maximumMatches = 4096

    static func tileJobs(
        for size: CGSize, pixelsPerPoint: Double, fineTileSide: CGFloat, layouts: [TileLayout]? = nil
    ) throws(SensitiveTextError) -> [(rect: CGRect, layout: TileLayout)] {
        let bounds = CGRect(origin: .zero, size: size)
        let layouts = layouts ?? TileLayout.standard(pixelsPerPoint: pixelsPerPoint, fineTileSide: fineTileSide)
        // Counted before any job exists, so an oversized capture costs nothing to refuse.
        let count = layouts.reduce(0) { total, layout in total + tileCount(for: size, layout: layout) }
        guard count <= maximumTiles else { throw .tooManyTiles }
        return layouts.flatMap { layout in
            tileRects(for: size, layout: layout).map { (rect: $0.intersection(bounds), layout: layout) }
        }.filter { !$0.rect.isEmpty }
    }

    /// Merges and outsets the collected matches. Any match that cannot be mapped onto the image fails
    /// the sweep, and so does a cancellation that arrives while this runs.
    static func finalRegions(
        _ found: [BoxedMatch], within bounds: CGRect, afterEntryCheck: () -> Void = {}
    ) throws -> [SensitiveRegion] {
        try Task.checkCancellation()
        afterEntryCheck()
        guard found.count <= maximumMatches else { throw SensitiveTextError.tooManyMatches }
        // Validated before padding: padding must never turn an unmappable box into a mask.
        guard found.allSatisfy({ isMappable($0.rect, within: bounds) }) else {
            throw SensitiveTextError.regionOutsideImage
        }
        let regions = try mergeRegions(found).map { match throws(SensitiveTextError) in
            try outset(match, within: bounds)
        }
        try Task.checkCancellation()
        return regions
    }

    /// A match and its box in source pixels (top-left origin).
    typealias BoxedMatch = (kind: SensitiveTextKind, rect: CGRect)

    private static func scanTile(
        of image: CGImage, sourceRect: CGRect, layout: TileLayout, kinds: Set<SensitiveTextKind>,
        languages: [Locale.Language], matcher: SensitiveTextMatcher, recognizer: TextRecognizer,
        imageIsOpaqueCanonical: Bool
    ) async throws -> [BoxedMatch] {
        try Task.checkCancellation()
        _ = try Self.tilePixelSize(for: sourceRect, scale: layout.scale)
        let uniformCheck = isUniformCanonicalTile(of: image, in: sourceRect, knownOpaque: imageIsOpaqueCanonical)
        if uniformCheck == true { return [] }
        let tile = try renderTile(
            of: image, sourceRect: sourceRect, scale: layout.scale, knownOpaqueCanonical: imageIsOpaqueCanonical)
        if uniformCheck == nil, isUniformCanonicalImage(tile) { return [] }
        let tileSize = CGSize(width: tile.width, height: tile.height)
        var matches = TileMatches()
        let observations = try await recognizer.recognizedObservations(tile, languages: languages).observations
        guard observations.count <= maximumObservationsPerTile else { throw SensitiveTextError.tooManyMatches }
        try Task.checkCancellation()
        try matchesAcrossFragments(
            of: observations, tileSize: tileSize, kinds: kinds, matcher: matcher, into: &matches)
        try matchesInAlternateReadings(of: observations, kinds: kinds, matcher: matcher, into: &matches)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        return try matches.items.map { kind, box throws(SensitiveTextError) in
            // A box Vision cannot place on the tile fails the sweep (R05); no height filter drops
            // a match after it was found (R03).
            guard isMappable(box, within: unit) else { throw .regionOutsideImage }
            return (kind, sourceBox(box, in: sourceRect))
        }
    }

    /// `box`, in a tile's unit square (Vision's bottom-left origin), in the source pixels the tile
    /// was cut from (top-left origin).
    static func sourceBox(_ box: CGRect, in sourceRect: CGRect) -> CGRect {
        CGRect(
            x: sourceRect.minX + box.minX * sourceRect.width, y: sourceRect.minY + (1 - box.maxY) * sourceRect.height,
            width: box.width * sourceRect.width, height: box.height * sourceRect.height)
    }

    /// A tile's matches in its unit square, refused past `maximumMatchesPerTile` as they arrive.
    struct TileMatches {
        private(set) var items: [(kind: SensitiveTextKind, box: CGRect)] = []

        mutating func append(_ kind: SensitiveTextKind, _ box: CGRect) throws(SensitiveTextError) {
            guard items.count < SensitiveTextScanner.maximumMatchesPerTile else { throw .tooManyMatches }
            items.append((kind, box))
        }
    }

    /// Vision often breaks one line into several observations, sometimes inside an address
    /// ("ana@acme" + ".com.br") or a number ("(47)" + "9" + "8888-7777"). Each run of neighbouring
    /// fragments is read as the single line it is.
    private static func matchesAcrossFragments(
        of observations: [RecognizedTextObservation], tileSize: CGSize, kinds: Set<SensitiveTextKind>,
        matcher: SensitiveTextMatcher, into matches: inout TileMatches
    ) throws(SensitiveTextError) {
        let fragments = observations.compactMap { observation in
            observation.topCandidates(1).first.map { Fragment(text: $0, box: observation.boundingBox.cgRect) }
        }
        let pixelBoxes = fragments.map {
            CGRect(
                x: $0.box.minX * tileSize.width, y: $0.box.minY * tileSize.height, width: $0.box.width * tileSize.width,
                height: $0.box.height * tileSize.height)
        }
        for run in fragmentRuns(pixelBoxes) {
            for line in fragmentReadings(run.map { (fragments[$0.index].text.string, $0.isGlued) }) {
                for match in matcher.matches(in: line.text, kinds: kinds) {
                    var box = CGRect.null
                    for (member, start) in zip(run, line.offsets) {
                        let fragment = fragments[member.index]
                        let length = (fragment.text.string as NSString).length
                        let lower = max(match.range.location, start)
                        let upper = min(NSMaxRange(match.range), start + length)
                        guard upper > lower else { continue }
                        box = box.union(try fragment.box(of: NSRange(location: lower - start, length: upper - lower)))
                    }
                    // Every match lies on some fragment of its line; one that maps to none fails.
                    guard !box.isNull else { throw .rangeUnmappable }
                    try matches.append(match.kind, box)
                }
            }
        }
    }

    /// A lower-ranked reading sometimes gets right the character the best one got wrong.
    private static func matchesInAlternateReadings(
        of observations: [RecognizedTextObservation], kinds: Set<SensitiveTextKind>, matcher: SensitiveTextMatcher,
        into matches: inout TileMatches
    ) throws(SensitiveTextError) {
        for observation in observations {
            for reading in observation.topCandidates(3).dropFirst() {
                for match in matcher.matches(in: reading.string, kinds: kinds) {
                    let range = try stringRange(match.range, in: reading.string)
                    try matches.append(
                        match.kind,
                        reading.boundingBox(for: range)?.boundingBox.cgRect ?? observation.boundingBox.cgRect)
                }
            }
        }
    }

    /// The one conversion from a UTF-16 range to a `String` range, at whole composed characters.
    static func stringRange(_ range: NSRange, in string: String) throws(SensitiveTextError) -> Range<String.Index> {
        let widened = (string as NSString).rangeOfComposedCharacterSequences(for: range)
        guard let converted = Range(widened, in: string) else { throw .rangeUnmappable }
        return converted
    }

    private struct Fragment {
        let text: RecognizedText
        /// Unit square, bottom-left origin.
        let box: CGRect

        /// Box of `local`, a non-empty UTF-16 range of this fragment's text.
        func box(of local: NSRange) throws(SensitiveTextError) -> CGRect {
            let range = try SensitiveTextScanner.stringRange(local, in: text.string)
            // Without a box for the match itself, cover the whole fragment rather than nothing.
            guard let matchBox = text.boundingBox(for: range)?.boundingBox.cgRect else { return box }
            // The match's own box can be shorter than the glyphs; the line's box spans their height.
            return CGRect(
                x: matchBox.minX, y: min(matchBox.minY, box.minY), width: matchBox.width,
                height: max(matchBox.maxY, box.maxY) - min(matchBox.minY, box.minY))
        }
    }

    // MARK: Tiles and regions

    /// True when `image` is canonical sRGB RGBA8 and every pixel is opaque (alpha == 255 or
    /// `noneSkipLast`), checked once per sweep with a 64-bit word-wide scan.
    static func isCanonicalOpaqueSRGB(_ image: CGImage) -> Bool {
        guard RenderRaster.isCanonicalSRGB(image), image.width > 0, image.height > 0 else { return false }
        if image.alphaInfo == .noneSkipLast { return true }
        let mask: UInt64 = 0xFF00_0000_FF00_0000
        return unsafe RenderRaster.withCanonicalBytes(in: image) { ptr, rowBytes, rawLen, _ in
            let widthBytes = rowBytes
            let raw = unsafe UnsafeRawBufferPointer(start: ptr, count: rawLen)
            if rowBytes == widthBytes {
                let total = widthBytes * image.height
                var i = 0
                while i + 32 <= total {
                    let w0 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                    let w1 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self))
                    let w2 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self))
                    let w3 = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self))
                    if ((w0 & w1 & w2 & w3) & mask) != mask { return false }
                    i += 32
                }
                while i + 8 <= total {
                    let w = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                    if (w & mask) != mask { return false }
                    i += 8
                }
                if i + 3 < total, unsafe raw[i + 3] != 255 { return false }
                return true
            }
            for y in 0..<image.height {
                var i = y * rowBytes
                let end = i + widthBytes
                while i + 8 <= end {
                    let w = UInt64(littleEndian: unsafe raw.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                    if (w & mask) != mask { return false }
                    i += 8
                }
                if i + 3 < end, unsafe raw[i + 3] != 255 { return false }
            }
            return true
        } ?? false
    }

    /// SIMD check for an exact constant canonical tile (min == max in every channel, so zero
    /// glyphs can exist). Early-exits within 16 rows on any textured tile. Returns `nil` when
    /// `image` is not canonical sRGB RGBA8.
    static func isUniformCanonicalTile(
        of image: CGImage, in sourceRect: CGRect, knownOpaque: Bool = false
    ) -> Bool? {
        guard RenderRaster.isCanonicalSRGB(image),
            sourceRect.minX.isFinite, sourceRect.minY.isFinite, sourceRect.width.isFinite, sourceRect.height.isFinite
        else { return nil }
        let x0 = max(0, Int(sourceRect.minX.rounded(.down)))
        let y0 = max(0, Int(sourceRect.minY.rounded(.down)))
        let x1 = min(image.width, Int(sourceRect.maxX.rounded(.up)))
        let y1 = min(image.height, Int(sourceRect.maxY.rounded(.up)))
        guard x1 > x0, y1 > y0 else { return true }
        return unsafe RenderRaster.withCanonicalBytes(in: image) { ptr, rowBytes, rawLen, opaqueAlpha in
            let skipAlpha = knownOpaque || opaqueAlpha
            let raw = unsafe UnsafeRawBufferPointer(start: ptr, count: rawLen)
            var minV = SIMD16<UInt8>(repeating: 255)
            var maxV = SIMD16<UInt8>(repeating: 0)
            var minR: UInt8 = 255, minG: UInt8 = 255, minB: UInt8 = 255, minA: UInt8 = 255
            var maxR: UInt8 = 0, maxG: UInt8 = 0, maxB: UInt8 = 0, maxA: UInt8 = 0

            @inline(__always)
            func hasContrast() -> Bool {
                let rMin = min(minR, min(min(minV[0], minV[4]), min(minV[8], minV[12])))
                let gMin = min(minG, min(min(minV[1], minV[5]), min(minV[9], minV[13])))
                let bMin = min(minB, min(min(minV[2], minV[6]), min(minV[10], minV[14])))
                let rMax = max(maxR, max(max(maxV[0], maxV[4]), max(maxV[8], maxV[12])))
                let gMax = max(maxG, max(max(maxV[1], maxV[5]), max(maxV[9], maxV[13])))
                let bMax = max(maxB, max(max(maxV[2], maxV[6]), max(maxV[10], maxV[14])))
                if rMax != rMin || gMax != gMin || bMax != bMin {
                    return true
                }
                if !skipAlpha {
                    let aMin = min(minA, min(min(minV[3], minV[7]), min(minV[11], minV[15])))
                    let aMax = max(maxA, max(max(maxV[3], maxV[7]), max(maxV[11], maxV[15])))
                    if aMax != aMin { return true }
                }
                return false
            }

            for y in y0..<y1 {
                var offset = y * rowBytes + x0 * 4
                let end = y * rowBytes + x1 * 4
                while offset + 16 <= end {
                    let v = unsafe raw.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
                    minV = pointwiseMin(minV, v)
                    maxV = pointwiseMax(maxV, v)
                    offset += 16
                }
                while offset + 4 <= end {
                    let r = unsafe raw[offset]
                    let g = unsafe raw[offset + 1]
                    let b = unsafe raw[offset + 2]
                    if r < minR { minR = r }
                    if g < minG { minG = g }
                    if b < minB { minB = b }
                    if r > maxR { maxR = r }
                    if g > maxG { maxG = g }
                    if b > maxB { maxB = b }
                    if !skipAlpha {
                        let a = unsafe raw[offset + 3]
                        if a < minA { minA = a }
                        if a > maxA { maxA = a }
                    }
                    offset += 4
                }
                if (y - y0) & 15 == 15, hasContrast() { return false }
            }
            return !hasContrast()
        }
    }

    static func isUniformCanonicalImage(_ image: CGImage) -> Bool {
        isUniformCanonicalTile(
            of: image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height), knownOpaque: false) == true
    }

    /// Pixel dimensions for resampling `sourceRect` at `scale`, keeping non-empty HiDPI slivers >= 1 px.
    static func tilePixelSize(for sourceRect: CGRect, scale: CGFloat) throws(SensitiveTextError) -> (
        width: Int, height: Int
    ) {
        guard sourceRect.width.isFinite, sourceRect.height.isFinite, sourceRect.width > 0, sourceRect.height > 0,
            scale.isFinite, scale > 0
        else { throw SensitiveTextError.tileUnavailable }
        let scaledWidth = (sourceRect.width * scale).rounded()
        let scaledHeight = (sourceRect.height * scale).rounded()
        guard scaledWidth.isFinite, scaledHeight.isFinite,
            scaledWidth <= Double(Int32.max), scaledHeight <= Double(Int32.max)
        else { throw SensitiveTextError.tileUnavailable }
        return (max(1, Int(scaledWidth)), max(1, Int(scaledHeight)))
    }

    /// Crops and resamples one tile onto an opaque white sRGB bitmap, whatever the source format.
    /// When `scale == 1` on a known-opaque canonical sRGB image with integral crop bounds, copies
    /// rows directly into a tightly packed `noneSkipLast` sRGB image without `CGContext` fill/draw.
    static func renderTile(
        of image: CGImage, sourceRect: CGRect, scale: CGFloat, knownOpaqueCanonical: Bool = false
    ) throws -> CGImage {
        let (width, height) = try tilePixelSize(for: sourceRect, scale: scale)
        if knownOpaqueCanonical, scale == 1, sourceRect.integral == sourceRect,
            let fast = copyOpaqueCanonicalTile(of: image, sourceRect: sourceRect, width: width, height: height)
        {
            return fast
        }
        guard let crop = image.cropping(to: sourceRect),
            let space = RenderRaster.colorSpace,
            // A nil data pointer: Core Graphics owns the bitmap memory.
            let context = unsafe CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw SensitiveTextError.tileUnavailable }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(crop, in: bounds)
        guard let tile = context.makeImage() else { throw SensitiveTextError.tileUnavailable }
        return tile
    }

    private static func copyOpaqueCanonicalTile(
        of image: CGImage, sourceRect: CGRect, width: Int, height: Int
    ) -> CGImage? {
        let x0 = Int(sourceRect.minX)
        let y0 = Int(sourceRect.minY)
        guard width > 0, height > 0, x0 >= 0, y0 >= 0, x0 + width <= image.width, y0 + height <= image.height,
            let space = RenderRaster.colorSpace
        else { return nil }
        let dstRowBytes = width * 4
        let totalBytes = dstRowBytes * height
        guard
            let copied = unsafe RenderRaster.withCanonicalBytes(
                in: image,
                { srcPtr, srcRowBytes, _, _ -> Data? in
                    guard let raw = unsafe malloc(totalBytes) else { return nil }
                    if x0 == 0 && srcRowBytes == dstRowBytes {
                        _ = unsafe memcpy(raw, srcPtr.advanced(by: y0 * srcRowBytes), totalBytes)
                    } else {
                        for row in 0..<height {
                            _ = unsafe memcpy(
                                raw.advanced(by: row * dstRowBytes),
                                srcPtr.advanced(by: (y0 + row) * srcRowBytes + x0 * 4), dstRowBytes)
                        }
                    }
                    return unsafe Data(bytesNoCopy: raw, count: totalBytes, deallocator: .free)
                }),
            let data = copied,
            let provider = CGDataProvider(data: data as CFData)
        else { return nil }
        return unsafe CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: dstRowBytes,
            space: space,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The same text is found by several tiles, sweeps and readings; collapse those into one.
    /// Inputs are sorted by a total order first, so the result does not depend on the order in
    /// which tiles finish. Callers reject non-finite boxes before merging (`finalRegions`).
    static func mergeRegions(_ regions: [BoxedMatch]) -> [BoxedMatch] {
        var merged: [BoxedMatch] = []
        let ordered = regions.sorted {
            ($0.rect.minY, $0.rect.minX, $0.rect.maxY, $0.rect.maxX, $0.kind.rawValue)
                < ($1.rect.minY, $1.rect.minX, $1.rect.maxY, $1.rect.maxX, $1.kind.rawValue)
        }
        for region in ordered {
            var current = region
            // A union can newly overlap a region accepted earlier, so keep absorbing until stable.
            while let index = merged.firstIndex(where: { overlapsSubstantially($0.rect, current.rect) }) {
                let other = merged.remove(at: index)
                let kind = other.rect.width >= current.rect.width ? other.kind : current.kind
                current = (kind, other.rect.union(current.rect))
            }
            merged.append(current)
        }
        return merged.sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
    }

    static func overlapsSubstantially(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = a.intersection(b)
        guard !overlap.isNull else { return false }
        let smallerArea = min(a.width * a.height, b.width * b.height)
        return smallerArea > 0 && overlap.width * overlap.height >= 0.25 * smallerArea
    }

    /// A finite box with positive area that shares a positive area with `bounds`.
    static func isMappable(_ rect: CGRect, within bounds: CGRect) -> Bool {
        guard !rect.isNull, rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
            rect.width > 0, rect.height > 0
        else { return false }
        let inside = rect.intersection(bounds)
        return !inside.isNull && inside.width > 0 && inside.height > 0
    }

    static func outset(_ match: BoxedMatch, within bounds: CGRect) throws(SensitiveTextError) -> SensitiveRegion {
        let rect = try outset(match.rect, within: bounds)
        return SensitiveRegion(
            kind: match.kind, rect: Rect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height))
    }

    /// Grows a box by `outsetFraction` of its height, rounds outward to whole pixels and clamps it
    /// to `bounds`. Throws when nothing of it lies inside: a match must never vanish. The one
    /// padding rule for every recognized box, matches and text lines alike.
    static func outset(_ box: CGRect, within bounds: CGRect) throws(SensitiveTextError) -> CGRect {
        let pad = max(1, (box.height * outsetFraction).rounded(.up))
        let grown = box.insetBy(dx: -pad, dy: -pad)
        let minX = max(bounds.minX, grown.minX.rounded(.down)), minY = max(bounds.minY, grown.minY.rounded(.down))
        let maxX = min(bounds.maxX, grown.maxX.rounded(.up)), maxY = min(bounds.maxY, grown.maxY.rounded(.up))
        guard maxX > minX, maxY > minY else { throw .regionOutsideImage }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

// MARK: - Tiling

/// One OCR sweep: how the capture is resampled and cut into tiles before Vision reads it.
///
/// Vision shrinks its input to a fixed working size, so small text on a large capture is lost
/// unless the capture is cut into tiles first, and text from a 1x display reads far better
/// enlarged. Fosco measured that tiles up to about 4 megapixels never dropped text on dense screens
/// while 8 megapixel ones occasionally lost a third of it. Sizes are in resampled pixels.
struct TileLayout: Equatable, Sendable {
    var scale: CGFloat
    var tileSide: CGFloat
    /// Text wider than this can be cut by a tile edge without being whole in the next tile.
    var horizontalOverlap: CGFloat
    /// Only has to cover one line of text.
    var verticalOverlap: CGFloat

    /// Text whose width is at most a sweep's horizontal overlap, and whose line is at most its
    /// vertical overlap, lies whole inside one of that sweep's tiles; wider text is cut by every
    /// tile, and each cut piece may not read as an address (R03). So the sweeps nest:
    ///
    /// - fine: about two pixels per point, where Vision reads small body text best, with tiles
    ///   overlapping by half (256 pt of text with 1024-px tiles, 512 pt with 2048) and by 96 pt of
    ///   line height;
    /// - middle: one pixel per point in 2048-px tiles overlapping by half, so body text up to
    ///   1024 pt wide is whole in one tile. At most a few tiles per capture;
    /// - coarse: a quarter of the fine scale, for headline-sized text wider than that. Its matches
    ///   on smaller text are kept too: a match is never dropped after it was found.
    ///
    /// A match found by several sweeps or tiles is merged into one region (`mergeRegions`).
    static func standard(pixelsPerPoint: Double, fineTileSide: CGFloat = 1024) -> [TileLayout] {
        let density = CGFloat(pixelsPerPoint.isFinite && pixelsPerPoint > 1 ? pixelsPerPoint : 1)
        return [
            TileLayout(
                scale: 2 / density, tileSide: fineTileSide, horizontalOverlap: fineTileSide / 2, verticalOverlap: 192),
            TileLayout(scale: 1 / density, tileSide: 2048, horizontalOverlap: 1024, verticalOverlap: 192),
            TileLayout(scale: 0.5 / density, tileSide: 2880, horizontalOverlap: 1440, verticalOverlap: 384),
        ]
    }
}

/// Source-pixel rectangles (top-left origin) covering the image, sized so every tile is at most
/// `tileSide` after resampling.
func tileRects(for size: CGSize, layout: TileLayout) -> [CGRect] {
    let columns = tileSpans(
        length: size.width, tile: layout.tileSide / layout.scale, overlap: layout.horizontalOverlap / layout.scale)
    let rows = tileSpans(
        length: size.height, tile: layout.tileSide / layout.scale, overlap: layout.verticalOverlap / layout.scale)
    return rows.flatMap { row in
        columns.map { column in CGRect(x: column.start, y: row.start, width: column.length, height: row.length) }
    }
}

/// How many tiles `tileRects` returns, computed without building them.
func tileCount(for size: CGSize, layout: TileLayout) -> Int {
    let tile = layout.tileSide / layout.scale
    return spanCount(length: size.width, tile: tile, overlap: layout.horizontalOverlap / layout.scale)
        * spanCount(length: size.height, tile: tile, overlap: layout.verticalOverlap / layout.scale)
}

func spanCount(length: CGFloat, tile: CGFloat, overlap: CGFloat) -> Int {
    guard length > tile, tile > overlap else { return 1 }
    return Int(((length - overlap) / (tile - overlap)).rounded(.up))
}

/// Evenly spread spans of equal length that cover `length` and overlap their neighbour by at least
/// `overlap`.
func tileSpans(length: CGFloat, tile: CGFloat, overlap: CGFloat) -> [(start: CGFloat, length: CGFloat)] {
    guard length > tile, tile > overlap else { return [(0, length)] }
    let count = CGFloat(spanCount(length: length, tile: tile, overlap: overlap))
    let span = ((length + (count - 1) * overlap) / count).rounded(.up)
    let step = (length - span) / (count - 1)
    return (0..<Int(count)).map { index in ((CGFloat(index) * step).rounded(.down), span) }
}

// MARK: - Fragment runs

/// Groups text fragments (boxes in pixels, any origin) into left-to-right runs on the same line
/// with no more than a word space between them. `isGlued` marks a fragment that touches the
/// previous one, i.e. the split fell inside a word.
func fragmentRuns(_ boxes: [CGRect]) -> [[(index: Int, isGlued: Bool)]] {
    var runs: [[(index: Int, isGlued: Bool)]] = []
    for index in boxes.indices.sorted(by: { boxes[$0].minX < boxes[$1].minX }) {
        let box = boxes[index]
        var closest: (run: Int, gap: CGFloat, height: CGFloat)?
        for (runIndex, run) in runs.enumerated() {
            guard let last = run.last.map({ boxes[$0.index] }) else { continue }
            let height = max(last.height, box.height)
            let sharedHeight = min(last.maxY, box.maxY) - max(last.minY, box.minY)
            let gap = box.minX - last.maxX
            guard sharedHeight >= 0.5 * min(last.height, box.height), gap >= -0.5 * height, gap <= 1.2 * height
            else { continue }
            if closest.map({ abs(gap) < abs($0.gap) }) ?? true { closest = (runIndex, gap, height) }
        }
        if let closest {
            runs[closest.run].append((index, closest.gap < 0.15 * closest.height))
        } else {
            runs.append([(index, false)])
        }
    }
    return runs
}

/// The joined line, then the other ways its gaps can be read, each only when it differs. Every extra
/// reading costs one match pass and can only add masks.
///
/// - Closed: Vision can split "ana@acme" from ".com.br" with a gap as wide as a word space.
/// - Closed after a dot too: "ana@acme." from "com.br". A sentence can end there as well, and
///   "git@example.org." joined to "status:ok" would read as something else than an address.
/// - Closed after every dot: "4111." from "1111", the parts of a session token. On its own, because "ana@gmail.c0m."
///   joined to "2024" would no longer read as an address.
/// - Open: two words can touch in Vision's boxes, and "ana@example.com" next to "Copy" reads as one
///   address with a wrong ending, or as none.
func fragmentReadings(_ parts: [(text: String, isGlued: Bool)]) -> [(text: String, offsets: [Int])] {
    let dashes: Set<Character> = ["-", "‐", "‑", "‒", "–", "—"]
    var closed = parts, closedAfterDot = parts, closedAtDots = parts, open = parts
    var followsAt = false
    for index in parts.indices.dropFirst() {
        open[index].isGlued = false
        let left = parts[index - 1].text.last, right = parts[index].text.first
        followsAt = followsAt || parts[index - 1].text.contains("@")
        let continues =
            left == "@" || left.map(dashes.contains) == true || right == "@" || right == "."
            || right.map(dashes.contains) == true
        if continues { closed[index].isGlued = true }
        if continues || (left == "." && followsAt && right?.isLowercase == true) {
            closedAfterDot[index].isGlued = true
        }
        if continues || left == "." { closedAtDots[index].isGlued = true }
    }
    var readings = [parts]
    for reading in [closed, closedAfterDot, closedAtDots, open]
    where !readings.contains(where: { $0.map(\.isGlued) == reading.map(\.isGlued) }) {
        readings.append(reading)
    }
    return readings.map(joinFragments)
}

/// Concatenates the fragments of a run, with a space unless a fragment is glued to the previous
/// one. `offsets` is where each fragment starts in the result, in UTF-16 units: grapheme counts do
/// not add up across fragments (a fragment can start with a combining mark).
func joinFragments(_ parts: [(text: String, isGlued: Bool)]) -> (text: String, offsets: [Int]) {
    var text = ""
    var offsets: [Int] = []
    for (position, part) in parts.enumerated() {
        if position > 0, !part.isGlued { text += " " }
        offsets.append(text.utf16.count)
        text += part.text
    }
    return (text, offsets)
}
