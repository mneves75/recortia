import CoreGraphics
import Darwin
import Foundation
import Imaging
import Synchronization
import Testing

@testable import MacPlatform

/// Another app keeps swapping two files under one name while the Library works on the one that it showed.
/// Between any look at a path and the next use of it there can be another file, so only what is checked on
/// the open file, or after the move, is right every time.
@Suite("Two files that keep changing places under one name", .serialized)
struct LibraryRaceTests {
    private static let shown = Data([200, 0, 0, 255]), other = Data([0, 0, 200, 255])

    private static func png(_ color: Data) throws -> Data {
        let pixels = Data((0..<64).flatMap { _ in color }) as CFData
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: pixels))
        let image = try #require(
            CGImage(
                width: 8, height: 8, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        return try StitchRenderer.renderPNG(images: [image, image])
    }

    private final class Flag: Sendable { let isOver = Atomic(false) }

    /// Swaps the two files from before `work` starts until it returns. On a thread of its own: beside other
    /// tests, a dispatch queue can leave the swaps waiting until the work is over.
    private static func swapping<Result>(
        _ a: URL, _ b: URL, inBursts: Bool = false, while work: () throws -> Result
    ) rethrows -> Result {
        let flag = Flag(), swapped = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        let (first, second) = (a.path, b.path)
        let rival = Thread {
            let result = unsafe renamex_np(first, second, UInt32(RENAME_SWAP))
            if result != 0 { Issue.record("The initial file swap failed") }
            swapped.signal()
            // Stitch checks ctime across two reads. An odd burst alternates which file stays
            // put long enough for both reads, while still racing exports during the burst.
            var swaps = 0
            while !flag.isOver.load(ordering: .relaxed) {
                _ = unsafe renamex_np(first, second, UInt32(RENAME_SWAP))
                swaps += 1
                if inBursts && swaps.isMultiple(of: 63) { Thread.sleep(forTimeInterval: 0.002) }
            }
            ended.signal()
        }
        rival.start()
        defer {
            flag.isOver.store(true, ordering: .relaxed)
            ended.wait()
        }
        swapped.wait()
        return try work()
    }

    @Test("An export has only the pictures that the list showed")
    func exportReadsWhatWasShown() throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(folder) }
        let a = folder.appending(path: "a.png"), hidden = folder.appending(path: ".other")
        try Self.png(Self.shown).write(to: a)
        try Self.png(Self.shown).write(to: folder.appending(path: "b.png"))
        try Self.png(Self.other).write(to: hidden)
        var identities = LibraryStore.ScanIdentities()
        let items = try LibraryStore().scan(root: folder, identities: &identities)
        try #require(items.count == 2)
        let expected = try LibraryStitchExporter.renderPNG(items: items, in: folder, listedBy: identities)
        var exported = 0, refused = 0
        try Self.swapping(a, hidden, inBursts: true) {
            // A count of tries says nothing about how often the rival got the processor.
            let end = ContinuousClock.now + .seconds(60)
            while exported < 400 || refused < 400, ContinuousClock.now < end {
                do {
                    let picture = try LibraryStitchExporter.renderPNG(items: items, in: folder, listedBy: identities)
                    exported += 1
                    guard picture == expected else {
                        Issue.record("export \(exported) has the picture of another file")
                        return
                    }
                } catch LibraryStitchExportError.changed {
                    refused += 1
                }
            }
        }
        #expect(exported > 20 && refused > 20, "the files did not change places: \(exported), \(refused)")
    }

    @Test("Undo brings back the file that went to the Trash, whichever it was")
    func undoBringsBackWhatWasMoved() throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(folder) }
        let store = LibraryStore()
        let name = UUID().uuidString
        let a = folder.appending(path: "\(name).png"), hidden = folder.appending(path: ".\(name)")
        let contents: Set<Data> = [try Self.png(Self.shown), try Self.png(Self.other)]
        for (url, data) in zip([a, hidden], contents) { try data.write(to: url) }
        var moved = 0
        let end = ContinuousClock.now + .seconds(60)
        while moved < 20, ContinuousClock.now < end {
            var identities = LibraryStore.ScanIdentities()
            let items = try store.scan(root: folder, identities: &identities)
            let outcome = try Self.swapping(a, hidden) { try store.trash(items, in: folder, listedBy: identities) }
            moved += outcome.records.count
            let left = try store.restore(outcome.records, in: folder)
            let found = Set([a, hidden].compactMap { try? Data(contentsOf: $0) })
            guard left.isEmpty, found == contents else {
                Issue.record("after \(moved) times, \(contents.count - found.count) file stayed in the Trash")
                for record in outcome.records { try? FileManager.default.removeItem(at: record.trashedURL) }
                return
            }
        }
        #expect(moved > 5, "only \(moved) went to the Trash")
    }
}
