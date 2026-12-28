import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

/// Links that a person did not type: from a QR code in a picture, from a server, from the update feed.
@Suite("Links show where they lead (FR-08)")
struct LinkPropertyTests {
    @Test("A link opens only the site that a person reads in it, whatever a code or a server sent")
    func linksOpenTheSiteTheyShow() {
        var random = SeededGenerator(seed: 0x11B4)
        let pieces = [
            "https", "http", "HTTPS", "file", "javascript", "://", ":", "//", "/", "\\", "@", "?", "#", "%", "%40",
            "%2F", "%5C", "%61", "%D0%B0", "а", "é", "\u{200B}", " ", "\t", "\n", "\u{0}", "user", "example.com",
            "evil.example", "127.0.0.1", "[::1]", ":443", ".", "-", "a?b=c",
        ]
        // The scheme, then a host in plain letters, then nothing, a port or what comes after the host.
        let readable = #/^https?:\/\/([a-z0-9.\-]+|\[[0-9a-f:.]+\])(:[0-9]*)?([\/?#].*)?$/#.ignoresCase()
        var opened = 0
        var offered = 0
        for _ in 0..<60_000 {
            let start = Int.random(in: 0...3, using: &random) == 0 ? "" : "https://"
            let text = (0..<Int.random(in: 1...6, using: &random)).reduce(start) { text, _ in
                text + (pieces.randomElement(using: &random) ?? "")
            }
            for url in [URL(string: text), URL(string: text, encodingInvalidCharacters: false)] {
                guard let url, ExternalLinkPolicy.canOpen(url) else { continue }
                opened += 1
                // Foundation writes what it cannot keep as it is with a percent sign, also in the text shown.
                let shown = url.absoluteString
                #expect(
                    shown.wholeMatch(of: readable) != nil && !shown.contains("\\"), "opens \(shown), made of \(text)")
            }
            // A code offers "Opens <host>" for exactly what is in it.
            if case .webURL(let url) = QRPayloadClassifier.classify(Data(text.utf8)).kind {
                offered += 1
                #expect(url.absoluteString == text && text.wholeMatch(of: readable) != nil, "offers \(url) for \(text)")
            }
        }
        #expect(opened > 5_000 && offered > 5_000, "\(opened) links could be opened, \(offered) codes offered one")
    }
}
