import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Synchronization
import Testing

@testable import Imaging

/// The preview, an export, a pin and a thumbnail can be drawn at the same time.
@Suite("Renders that run at the same time")
struct RenderConcurrencyTests {
    /// Core Graphics mixed up the colors of smooth shapes that two threads drew at once: from one row on,
    /// a shape had the color of another picture. It needs more than about five colors, so each document
    /// has its own.
    @Test("Each picture has the pixels it has when it is drawn alone")
    func concurrentRendersAgree() throws {
        let image = try ImageDecoder.canonicalize(
            ChartFixture.solid(width: 26, height: 25, color: .init(120, 160, 90, 255))
        ).image
        let asset = ImageAssetInfo(id: AssetID(), pixelSize: PixelSize(width: 26, height: 25), origin: .imported)
        let documents = (0..<12).map { index in
            var document = Document(asset: asset)
            let ink = RGBA(r: UInt8(index * 20), g: UInt8(200 - index * 9), b: 90, a: UInt8(80 + index * 12))
            let at = Rect<DocumentSpace>(x: 3, y: 2, width: 9 + Double(index), height: 18)
            document.annotations = [
                Annotation(kind: .ellipse(at), style: .init(stroke: ink, fill: ink.withAlpha(90), lineWidth: 2)),
                Annotation(
                    kind: .line(start: Point(x: 2, y: 20), end: Point(x: 20, y: 3)),
                    style: .init(stroke: ink, fill: nil, lineWidth: 3)),
            ]
            if index.isMultiple(of: 3) {
                document.presentation.background = .solid(ink)
                document.presentation.padding = 20
                document.presentation.cornerRadius = 7
                document.presentation.shadow = .init(radius: 6, offsetY: 4, opacity: 0.6)
            }
            return document
        }
        @Sendable func pixels(_ document: Document) -> Data? {
            try? RenderEngine.render(document, sources: [asset.id: image], scale: 2).dataProvider?.data as Data?
        }
        let alone = documents.map(pixels)
        try #require(alone.allSatisfy { $0 != nil })
        let wrong = Mutex<[Int: Int]>([:])
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for turn in 0..<400 {
                let index = (turn + thread) % documents.count
                if pixels(documents[index]) != alone[index] { wrong.withLock { $0[index, default: 0] += 1 } }
            }
        }
        #expect(wrong.withLock { $0 } == [:], "document: how many of its renders differ")
    }
}
