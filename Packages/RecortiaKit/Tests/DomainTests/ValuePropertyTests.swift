import Foundation
import Testing

@testable import Domain

/// Rules for values that come from a file, a person or a calculation.
@Suite("Any name and any number")
struct ValuePropertyTests {
    @Test("The number in a counting name is read back, whatever stands around it")
    func countersAreReadBack() throws {
        var random = DomainSplitMix64(seed: 0xC0)
        let pieces = ["{date}", "{time}", "7", "1", "0", "2026", " ", "-", "Shot", "(", ")", "é"]
        for _ in 0..<4_000 {
            func some() -> String {
                (0..<Int.random(in: 0...3, using: &random)).map { _ in pieces.randomElement(using: &random) ?? "" }
                    .joined()
            }
            let text = "a\(some()){counter}\(some())\(Bool.random(using: &random) ? "{counter}" : "")"
            let template = try FilenameTemplate(validating: text)
            let name = template.name(
                for: Date(timeIntervalSince1970: Double(Int.random(in: 0...4_000_000_000, using: &random))),
                format: .png, timeZone: .gmt)
            let number = Int.random(in: 1...(Bool.random(using: &random) ? 30 : 999_999_999), using: &random)
            let found = name.number(in: name.name(attempt: number)).map { name.name(attempt: $0) }
            // Two numbers can give the same name, such as "a11" from "a{counter}1" and "a1{counter}".
            #expect(found == name.name(attempt: number), "\(text) with \(number)")
        }
    }

    @Test("What a rectangle calls valid has only finite edges, corners and middles")
    func validRectangles() {
        let numbers = [
            0, 1, -1, 0.5, 1e9, -1e9, 1e300, -1e300, .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
            .leastNonzeroMagnitude, .infinity, -.infinity, .nan,
        ]
        var valid = 0
        for x in numbers {
            for y in numbers {
                for width in numbers {
                    for height in numbers {
                        let rect = Rect<DocumentSpace>(x: x, y: y, width: width, height: height)
                        guard rect.isValid else { continue }
                        valid += 1
                        let derived = [rect.midX, rect.midY] + rect.corners.flatMap { [$0.x, $0.y] }
                        let isFinite = derived.allSatisfy(\.isFinite)
                        #expect(isFinite, "\(rect)")
                        #expect(rect.minX <= rect.maxX && rect.minY <= rect.maxY, "\(rect)")
                    }
                }
            }
        }
        #expect(valid > 1_000)
    }
}
