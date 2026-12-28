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

    /// Swaps the two files until `work` returns.
    private static func swapping<Result>(_ a: URL, _ b: URL, while work: () throws -> Result) rethrows -> Result {
        let flag = Flag(), group = DispatchGroup()
        let (first, second) = (a.path, b.path)
        DispatchQueue.global().async(group: group) {
            while !flag.isOver.load(ordering: .relaxed) { _ = unsafe renamex_np(first, second, UInt32(RENAME_SWAP)) }
        }
        defer {
            flag.isOver.store(true, ordering: .relaxed)
            group.wait()
        }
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
        try Self.swapping(a, hidden) {
            for _ in 0..<4_000 where exported < 400 || refused < 400 {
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
        for _ in 0..<60 {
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
