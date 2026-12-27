import CoreGraphics
import Domain
import Foundation
import ImageIO
import MacPlatform
import Testing
import UniformTypeIdentifiers

@testable import Features

@Suite("LibraryModel thumbnail concurrency and cancellation")
@MainActor
struct LibraryConcurrencyTests {
    private static func makePNG(width: Int, height: Int) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.setFillColor(red: 0.12, green: 0.47, blue: 0.82, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @Test("Concurrent thumbnail loads finish cleanly even when half are cancelled mid-flight")
    func concurrentLoadsAndCancellationDoNotDeadlockOrLeakSlots() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-lib-conc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = LibraryStore()
        let png = try Self.makePNG(width: 400, height: 240)
        for i in 0..<12 {
            let snap = ShareSnapshot(
                documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 400, height: 240), bytes: png,
                filename: ExportName(literal: "shot-\(i).png"))
            _ = try store.save(snap, in: root, appName: nil, organizeByApp: false)
        }

        let model = LibraryModel()
        model.reload(root: root)
        #expect(model.items.count == 12)

        // Launch all 12 thumbnail loads concurrently and cancel every even one immediately.
        var tasks: [Task<CGImage?, Never>] = []
        for (index, item) in model.items.enumerated() {
            let task = Task { await model.loadThumbnail(for: item, in: root) }
            if index.isMultiple(of: 2) { task.cancel() }
            tasks.append(task)
        }
        var oddImages = 0
        for (index, task) in tasks.enumerated() {
            let image = await task.value
            if !index.isMultiple(of: 2), image != nil { oddImages += 1 }
        }
        #expect(oddImages == 6)

        // Clear and reload one cancelled item to prove no concurrency slot was leaked.
        model.clearThumbnails()
        #expect(model.cachedThumbnailCount == 0)
        let reloaded = await model.loadThumbnail(for: model.items[0], in: root)
        #expect(reloaded != nil)
        #expect(model.cachedThumbnailCount == 1)
    }
}
