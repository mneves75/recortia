import AppKit
import Domain
import Foundation
import Imaging
import Synchronization
import Testing

@testable import MacPlatform

@Suite("Image input: bounded file reads (FR-03, IO-01)")
struct ImageInputFileTests {
    /// A file of exactly `size` bytes: the PNG signature, then a sparse extension, so it is fast
    /// to create and uses no real disk space.
    private func sparseFile(size: UInt64, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("input-\(size).png")
        #expect(FileManager.default.createFile(atPath: url.path, contents: TestSupport.pngSignature))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: size)
        try handle.close()
        return url
    }

    @Test("A file of exactly 64 MiB is read in full")
    func exactlyAtLimit() throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(folder) }
        let url = try sparseFile(size: UInt64(ImportLimits.maxCompressedBytes), in: folder)
        let data = try ImageInput.readFile(at: url)
        #expect(data.count == ImportLimits.maxCompressedBytes)
        #expect(data.prefix(8) == TestSupport.pngSignature)
    }

    @Test("A large non-image named .png is refused after its first bytes, without reading the rest")
    func nonImageRefusedFromItsSignature() throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(folder) }
        let url = folder.appendingPathComponent("notes.png")
        #expect(FileManager.default.createFile(atPath: url.path, contents: Data("plain text notes".utf8)))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 32 << 20)
        try handle.close()
        var requested = 0
        #expect(throws: ImportError.unsupportedFormat) {
            try ImageInput.readFile(at: url) { handle, count in
                requested += count
                return try handle.read(upToCount: count)
            }
        }
        #expect(requested <= 8, "requested \(requested) bytes")
    }

    @Test("A file one byte over 64 MiB is rejected")
    func oneByteOver() throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(folder) }
        let url = try sparseFile(size: UInt64(ImportLimits.maxCompressedBytes) + 1, in: folder)
        #expect(throws: ImportError.tooManyBytes) { try ImageInput.readFile(at: url) }
    }

    /// Resumes a continuation at most once; the read and the deadline race for it.
    private final class Once: Sendable {
        private let claimed = Mutex(false)
        func claim() -> Bool {
            claimed.withLock { taken in
                defer { taken = true }
                return !taken
            }
        }
    }

    /// `readFile` on a GCD thread, or nil when it has not returned within `seconds`.
    private func readFile(at url: URL, deadline seconds: Double) async -> Result<Data, ImportError>? {
        await withCheckedContinuation { continuation in
            let once = Once()
            DispatchQueue.global().async {
                let result = Result<Data, ImportError> { () throws(ImportError) in try ImageInput.readFile(at: url) }
                if once.claim() { continuation.resume(returning: result) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    @Test("A FIFO is refused at once instead of blocking the open until a writer appears")
    func fifoIsRefusedWithoutBlocking() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(folder) }
        let fifo = folder.appendingPathComponent("pipe.png")
        try #require(Darwin.mkfifo(fifo.path, 0o600) == 0)
        let outcome = await readFile(at: fifo, deadline: 2)
        if outcome == nil {
            // Regression: the reader is stuck in open(2). Open the write end so it returns.
            let writer = Darwin.open(fifo.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { Darwin.close(writer) }
        }
        #expect(outcome != nil, "readFile blocked on a FIFO")
        #expect(outcome.map { if case .failure(.unreadable) = $0 { true } else { false } } == true)
    }

    @Test("A symbolic link, even to a regular file, is not followed")
    func symlinkIsRefused() throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(folder) }
        let target = folder.appendingPathComponent("real.png")
        try (TestSupport.pngSignature + Data([1, 2, 3])).write(to: target)
        #expect(try ImageInput.readFile(at: target).count == 11)  // control: the target itself reads
        let link = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: ImportError.unreadable) { try ImageInput.readFile(at: link) }
    }
}

@MainActor
@Suite("Image input: explicit pasteboard reads (FR-03, IO-01)")
struct ImageInputPasteboardTests {
    private let jpeg = NSPasteboard.PasteboardType("public.jpeg")

    @Test("PNG is preferred over TIFF when both are present")
    func prefersPNG() throws {
        let pasteboard = TestSupport.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(Data([1]), forType: .tiff)
        item.setData(Data([2]), forType: .png)
        pasteboard.writeObjects([item])
        #expect(try ImageInput.readPasteboard(pasteboard) == Data([2]))
    }

    @Test("JPEG is read; TIFF-only pasteboard throws unsupportedFormat without materializing TIFF bytes")
    func jpegThenTIFF() throws {
        final class GuardedTIFFProvider: NSObject, NSPasteboardItemDataProvider {
            var materializationCount = 0
            func pasteboard(
                _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                provideDataForType type: NSPasteboard.PasteboardType
            ) {
                materializationCount += 1
                item.setData(Data(repeating: 0x4D, count: 64), forType: type)
            }
        }
        let pasteboard = TestSupport.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setData(Data([3]), forType: jpeg)
        #expect(try ImageInput.readPasteboard(pasteboard) == Data([3]))

        pasteboard.clearContents()
        let provider = GuardedTIFFProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.tiff])
        pasteboard.writeObjects([item])
        #expect(throws: ImportError.unsupportedFormat) { try ImageInput.readPasteboard(pasteboard) }
        #expect(provider.materializationCount == 0, "TIFF payload must never be fetched from the pasteboard")
    }

    @Test("Text, file URLs, and empty pasteboards yield nothing")
    func nonImageContent() throws {
        let pasteboard = TestSupport.privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        #expect(try ImageInput.readPasteboard(pasteboard) == nil)
        pasteboard.setString("https://example.com/image.png", forType: .string)
        #expect(try ImageInput.readPasteboard(pasteboard) == nil)
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/image.png") as NSURL])
        #expect(try ImageInput.readPasteboard(pasteboard) == nil)
    }
}

@Suite("External links open only for http and https (FR-08, THREAT_MODEL)")
struct ExternalLinkPolicyTests {
    @Test(
        "Web URLs with a host are allowed",
        arguments: ["https://example.com", "http://example.com/a?b=c", "HTTPS://EXAMPLE.COM/path"])
    func allowsWeb(string: String) throws {
        #expect(ExternalLinkPolicy.canOpen(try #require(URL(string: string))))
    }

    @Test(
        "Every other scheme, and web URLs without a host, are refused",
        arguments: [
            "file:///etc/passwd", "javascript:alert(1)", "mailto:a@example.com", "ftp://example.com",
            "x-apple.systempreferences:com.apple.preference.security", "sms:123", "data:text/plain,hi",
            "https:", "http:///path", "recortia://open", "ssh://host",
        ])
    func refusesOthers(string: String) throws {
        #expect(!ExternalLinkPolicy.canOpen(try #require(URL(string: string))))
    }

    @Test(
        "Web URLs with a user or password component are refused (the host is not what it looks like)",
        arguments: [
            "https://trusted@evil.example", "https://trusted.example@evil.example/login",
            "http://user:pass@example.com/", "https://:pw@example.com", "https://@example.com",
        ])
    func refusesUserInfo(string: String) throws {
        #expect(!ExternalLinkPolicy.canOpen(try #require(URL(string: string))))
    }

    @Test(
        "Percent-encoded or non-ASCII hosts are refused (SEC-10)",
        arguments: [
            "https://trusted.com%40evil.com",
            "https://evil.com%23.trusted.com",
            "https://%D0%B0pple.com",
            "https://ex%61mple.com",
        ])
    func refusesPercentEncodedOrNonASCIIHosts(string: String) throws {
        let url = try #require(URL(string: string))
        #expect(!ExternalLinkPolicy.canOpen(url))
    }

    @Test("URLs with raw whitespace or control characters in absoluteString are refused (SEC-10)")
    func refusesRawWhitespaceOrControlCharacters() {
        for raw in ["https://example.com/a b", "https://example.com/a\nb", "https://example.com/a\tb"] {
            if let url = URL(string: raw, encodingInvalidCharacters: false) {
                #expect(!ExternalLinkPolicy.canOpen(url))
            }
        }
    }
}
