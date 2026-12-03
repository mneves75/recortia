import Domain
import Features
import Foundation
import MacPlatform
import Testing

/// Independent review check of `LibraryModel` (ADR-015 amendment): a disk step started for one
/// library folder must not pull the window back to it, nor leave its Undo on another folder.
@MainActor
@Suite("Library model review (ADR-015 amendment)")
struct LibraryModelReviewTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recortia-libmodel-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    @Test("Changing the library folder while a Trash runs keeps the new folder and no stale Undo")
    func folderChangeDuringTrash() async throws {
        let rootA = try makeTempDir()
        let rootB = try makeTempDir()
        let bin = try makeTempDir()
        defer { for d in [rootA, rootB, bin] { try? FileManager.default.removeItem(at: d) } }
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: rootA.appendingPathComponent("A.png"))

        let model = LibraryModel(
            store: LibraryStore(trasher: { url in
                Thread.sleep(forTimeInterval: 0.4)
                let target = bin.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: target)
                return target
            }))
        await model.refresh(root: rootA)
        #expect(model.items.count == 1)

        let trash = Task { await model.trash(model.items) }
        try await Task.sleep(for: .milliseconds(100))
        await model.refresh(root: rootB)
        await trash.value

        #expect(model.rootURL == rootB, "the window stays on the folder the person chose last")
        #expect(!model.canUndo, "Undo for folder A must not apply to folder B")
    }
}
