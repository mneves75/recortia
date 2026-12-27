import CoreGraphics
import Domain
import Foundation
import ImageIO
import Testing

@testable import MacPlatform

@Suite("Track 4: LibraryPDFExporter sanitized multi-page PDF export")
struct LibraryPDFExporterTests {
    private static func makeValidPNGBytes(width: Int = 32, height: Int = 24) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.15, green: 0.45, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        try #require(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @Test("Exports sanitized library PNGs to a valid multi-page PDF and refuses symlinks/empty/corrupt input")
    func exportsMultiPagePDFAndEnforcesSafety() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(root) }

        #expect(throws: LibraryPDFExportError.emptySelection) {
            _ = try LibraryPDFExporter.renderPDF(items: [], in: root)
        }

        let pngBytes = try Self.makeValidPNGBytes()
        let snap1 = ShareSnapshot(
            documentID: DocumentID(), revision: 1, privacyEpoch: 1, format: .png,
            pixelSize: PixelSize(width: 32, height: 24), bytes: pngBytes, filename: ExportName(literal: "shot-1.png"))
        let snap2 = ShareSnapshot(
            documentID: DocumentID(), revision: 2, privacyEpoch: 1, format: .png,
            pixelSize: PixelSize(width: 32, height: 24), bytes: pngBytes, filename: ExportName(literal: "shot-2.png"))

        let store = LibraryStore()
        let item1 = try store.save(snap1, in: root, appName: nil, organizeByApp: false)
        let item2 = try store.save(snap2, in: root, appName: "Notes", organizeByApp: true)

        let pdfData = try LibraryPDFExporter.renderPDF(items: [item1, item2], in: root)
        #expect(pdfData.starts(with: Data("%PDF-".utf8)))
        let provider = try #require(CGDataProvider(data: pdfData as CFData))
        let pdf = try #require(CGPDFDocument(provider))
        #expect(pdf.numberOfPages == 2)
        // Media box must match exact image dimensions (passed as CFData per Core Graphics contract).
        let page1 = try #require(pdf.page(at: 1))
        #expect(page1.getBoxRect(.mediaBox) == CGRect(x: 0, y: 0, width: 32, height: 24))
        // SEC-44: zero Quartz /Info metadata keys (/Producer, /CreationDate, /ModDate).
        if let info = pdf.info {
            #expect(CGPDFDictionaryGetCount(info) == 0)
        }
        let ascii = String(decoding: pdfData, as: UTF8.self)
        #expect(!ascii.contains("/Producer"))
        #expect(!ascii.contains("/CreationDate"))
        #expect(!ascii.contains("/ModDate"))

        // Symlinked library root must be rejected fail-closed (`O_NOFOLLOW` on root directly).
        let symlinkRoot = root.deletingLastPathComponent()
            .appendingPathComponent("recortia-lib-root-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: symlinkRoot) }
        #expect(throws: LibraryPDFExportError.unsafePath) {
            _ = try LibraryPDFExporter.renderPDF(items: [item1], in: symlinkRoot)
        }
        #expect(store.loadThumbnail(for: item1, in: symlinkRoot) == nil)

        // Export via POSIXFileSystem.save succeeds and refuses symlink destinations.
        let outPDF = root.appendingPathComponent("bundle.pdf")
        // A lock while the pages were drawn: nothing is written.
        let withdrawn = ExportLease()
        withdrawn.revoke()
        #expect(throws: LibraryPDFExportError.canceled) {
            try LibraryPDFExporter.export(items: [item1, item2], in: root, to: outPDF, lease: withdrawn)
        }
        #expect(!FileManager.default.fileExists(atPath: outPDF.path))
        try LibraryPDFExporter.export(items: [item1, item2], in: root, to: outPDF)
        #expect(FileManager.default.fileExists(atPath: outPDF.path))
        let symlinkDest = root.appendingPathComponent("out-link.pdf")
        try FileManager.default.createSymbolicLink(at: symlinkDest, withDestinationURL: outPDF)
        #expect(throws: LibraryPDFExportError.unsafePath) {
            try LibraryPDFExporter.export(items: [item1], in: root, to: symlinkDest)
        }

        // The second capture was replaced after the list was read, and then its folder went.
        var listed = LibraryStore.ScanIdentities()
        let rows = try store.scan(root: root, identities: &listed)
        let second = root.appendingPathComponent(item2.relativePath)
        let bytes = try Data(contentsOf: second)
        try FileManager.default.removeItem(at: second)
        try bytes.write(to: second)
        let ordered = try [item1, item2].map { item in
            try #require(rows.first { $0.relativePath == item.relativePath })
        }
        for removesFolder in [false, true] {
            if removesFolder { try FileManager.default.removeItem(at: second.deletingLastPathComponent()) }
            #expect(throws: LibraryPDFExportError.changed) {
                _ = try LibraryPDFExporter.renderPDF(items: ordered, in: root, listedBy: listed)
            }
            #expect(throws: LibraryStitchExportError.changed) {
                _ = try LibraryStitchExporter.renderPNG(items: ordered, in: root, listedBy: listed)
            }
        }

        // Corrupt non-PNG file in library must fail closed as `.unreadableItem`.
        let corruptItem = try store.save(TestSupport.snapshot(), in: root, appName: nil, organizeByApp: false)
        #expect(throws: LibraryPDFExportError.unreadableItem) {
            _ = try LibraryPDFExporter.renderPDF(items: [corruptItem], in: root)
        }

        // Symlink inside library folder must be rejected fail-closed (`O_NOFOLLOW`).
        let symlink = root.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(
            at: symlink, withDestinationURL: root.appendingPathComponent(item1.relativePath))
        let symlinkItem = LibraryItem(
            relativePath: "link.png", filename: "link.png", folderName: nil, createdAt: Date(), byteCount: 100)
        #expect(throws: LibraryPDFExportError.unsafePath) {
            _ = try LibraryPDFExporter.renderPDF(items: [symlinkItem], in: root)
        }
    }
}
