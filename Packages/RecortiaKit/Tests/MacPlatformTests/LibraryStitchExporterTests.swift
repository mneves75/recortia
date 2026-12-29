import CoreGraphics
import Darwin
import Domain
import Foundation
import ImageIO
import RecortiaFixtures
import Testing

@testable import MacPlatform

@Suite("LibraryStitchExporter & DiagnosticsLog reveal safety (SEC-43)")
struct LibraryStitchExporterTests {
    private static func pngBytes(r: CGFloat, g: CGFloat, b: CGFloat, width: Int = 40, height: Int = 30) throws -> Data {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        try #require(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @Test(
        "Stitches 2+ library PNGs without metadata and rejects symlinks, traversal, invalid counts, and corrupt files")
    func stitchExportsCleanlyAndFailsClosed() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(root) }

        let store = LibraryStore()
        let item1 = try store.save(
            ShareSnapshot(
                documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 40, height: 30), bytes: try Self.pngBytes(r: 0.1, g: 0.3, b: 0.8),
                filename: ExportName(literal: "shot-1.png")),
            in: root, appName: nil, organizeByApp: false)
        let item2 = try store.save(
            ShareSnapshot(
                documentID: DocumentID(), revision: 2, privacyEpoch: 1, format: .png,
                pixelSize: PixelSize(width: 40, height: 30), bytes: try Self.pngBytes(r: 0.8, g: 0.2, b: 0.2),
                filename: ExportName(literal: "shot-2.png")),
            in: root, appName: "Notes", organizeByApp: true)

        #expect(throws: LibraryStitchExportError.invalidCount) {
            _ = try LibraryStitchExporter.renderPNG(items: [item1], in: root)
        }
        #expect(throws: LibraryStitchExportError.invalidCount) {
            _ = try LibraryStitchExporter.renderPNG(items: Array(repeating: item1, count: 13), in: root)
        }

        let outURL = root.appendingPathComponent("stitched.png")
        let withdrawn = ExportLease()
        withdrawn.revoke()
        #expect(throws: LibraryStitchExportError.canceled) {
            try LibraryStitchExporter.export(items: [item1, item2], in: root, to: outURL, lease: withdrawn)
        }
        #expect(!FileManager.default.fileExists(atPath: outURL.path))
        try LibraryStitchExporter.export(items: [item1, item2], in: root, to: outURL)
        let written = try Data(contentsOf: outURL)
        let chunks = try ContainerInspector.pngChunkTypes(written)
        let allowed: Set<String> = ["IHDR", "PLTE", "tRNS", "sRGB", "iCCP", "gAMA", "cHRM", "IDAT", "IEND"]
        #expect(chunks.first == "IHDR" && chunks.last == "IEND")
        #expect(Set(chunks).isSubset(of: allowed))
        #expect(ContainerInspector.propertyKeys(written).isDisjoint(with: ["{Exif}", "{TIFF}", "{GPS}", "{IPTC}"]))

        let symlinkRoot = root.deletingLastPathComponent()
            .appendingPathComponent("recortia-stitch-root-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: symlinkRoot) }
        #expect(throws: LibraryStitchExportError.unsafePath) {
            _ = try LibraryStitchExporter.renderPNG(items: [item1, item2], in: symlinkRoot)
        }

        let itemLink = root.appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(
            at: itemLink, withDestinationURL: root.appendingPathComponent(item1.relativePath))
        let linkItem = LibraryItem(
            relativePath: "escape.png", filename: "escape.png", folderName: nil, createdAt: Date(), byteCount: 64)
        #expect(throws: LibraryStitchExportError.unsafePath) {
            _ = try LibraryStitchExporter.renderPNG(items: [item1, linkItem], in: root)
        }

        let traversalItem = LibraryItem(
            relativePath: "../escape.png", filename: "escape.png", folderName: nil, createdAt: Date(), byteCount: 64)
        #expect(throws: LibraryStitchExportError.unsafePath) {
            _ = try LibraryStitchExporter.renderPNG(items: [item1, traversalItem], in: root)
        }

        let destLink = root.appendingPathComponent("out-link.png")
        try FileManager.default.createSymbolicLink(at: destLink, withDestinationURL: outURL)
        #expect(throws: LibraryStitchExportError.unsafePath) {
            try LibraryStitchExporter.export(items: [item1, item2], in: root, to: destLink)
        }

        let corrupt = try store.save(TestSupport.snapshot(), in: root, appName: nil, organizeByApp: false)
        #expect(throws: LibraryStitchExportError.unreadableItem) {
            _ = try LibraryStitchExporter.renderPNG(items: [item1, corrupt], in: root)
        }
    }

    @Test("LibraryStitchExporter handles non-square JPEGs with EXIF orientations 5-8 without metadata")
    func stitchHandlesEXIFOrientations5Through8() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(root) }

        func jpegBytes(width: Int, height: Int, orientation: Int) throws -> Data {
            let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let ctx = try #require(
                CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let image = try #require(ctx.makeImage())
            let data = NSMutableData()
            let dest = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
            let props: [CFString: Any] = [
                kCGImagePropertyOrientation: orientation,
                kCGImageDestinationLossyCompressionQuality: 0.9,
            ]
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
            try #require(CGImageDestinationFinalize(dest))
            return data as Data
        }

        let items = try [5, 6, 7, 8].map { orientation -> LibraryItem in
            let name = "exif-\(orientation).jpg"
            let bytes = try jpegBytes(width: 160, height: 80, orientation: orientation)
            try bytes.write(to: root.appendingPathComponent(name))
            return LibraryItem(
                relativePath: name, filename: name, folderName: nil, createdAt: Date(),
                byteCount: Int64(bytes.count))
        }

        let expectedPlan = try StitchLayout.arrange(
            sizes: Array(repeating: PixelSize(width: 80, height: 160), count: 4))
        let stitched = try LibraryStitchExporter.renderPNG(items: items, in: root)
        let chunks = try ContainerInspector.pngChunkTypes(stitched)
        let allowed: Set<String> = ["IHDR", "PLTE", "tRNS", "sRGB", "iCCP", "gAMA", "cHRM", "IDAT", "IEND"]
        #expect(chunks.first == "IHDR" && chunks.last == "IEND")
        #expect(Set(chunks).isSubset(of: allowed))
        #expect(ContainerInspector.propertyKeys(stitched).isDisjoint(with: ["{Exif}", "{TIFF}", "{GPS}", "{IPTC}"]))
        let source = try #require(CGImageSourceCreateWithData(stitched as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyPixelWidth] as? Int == expectedPlan.canvasSize.width)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == expectedPlan.canvasSize.height)
    }

    @Test("readPinnedLibraryFileWithStamp accepts unchanged files and rejects same-size in-place rewrites")
    func pinnedFileStampRejectsSameSizeRewrite() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(root) }
        let fileURL = root.appendingPathComponent("pinned.png")
        try Data("abcd".utf8).write(to: fileURL)
        let item = LibraryItem(
            relativePath: "pinned.png", filename: "pinned.png", folderName: nil, createdAt: Date(), byteCount: 4)

        let rootFD = try LibraryStore.openLibraryRoot(root)
        defer { close(rootFD) }
        let leafFD = try LibraryStore.openPinnedLibraryFile(item, inRootFD: rootFD)
        defer { close(leafFD) }

        let first = try LibraryStore.readPinnedLibraryFileWithStamp(leafFD)
        #expect(first.data == Data("abcd".utf8))
        let second = try LibraryStore.readPinnedLibraryFileWithStamp(leafFD, expectedStamp: first.stamp)
        #expect(second.data == Data("abcd".utf8))

        let writeFD = open(fileURL.path, O_WRONLY)
        try #require(writeFD >= 0)
        defer { close(writeFD) }
        let replacement = Array("wxyz".utf8)
        let written = replacement.withUnsafeBytes { raw -> Int in
            pwrite(writeFD, raw.baseAddress, raw.count, 0)
        }
        try #require(written == replacement.count)
        let future = Date().addingTimeInterval(2)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: fileURL.path)

        #expect(throws: LibraryStoreError.unsafePath) {
            _ = try LibraryStore.readPinnedLibraryFileWithStamp(leafFD, expectedStamp: first.stamp)
        }
    }

    @Test("DiagnosticsLog.revealableFileURL reveals only regular non-symlink diagnostics files")
    func revealableLogRejectsSymlink() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(root) }
        let logDir = root.appending(path: "Logs/Recortia", directoryHint: .isDirectory)
        let log = DiagnosticsLog(directory: logDir)
        #expect(await log.revealableFileURL() == nil)
        #expect(await log.append(.textRecognitionFinished(lines: 1, duration: .milliseconds(5)), at: Date()))
        #expect(await log.revealableFileURL() == log.fileURL)

        let secret = root.appending(path: "secret.txt", directoryHint: .notDirectory)
        try Data("private".utf8).write(to: secret)
        try FileManager.default.removeItem(at: log.fileURL)
        try FileManager.default.createSymbolicLink(at: log.fileURL, withDestinationURL: secret)
        #expect(await log.revealableFileURL() == nil)
    }
}
