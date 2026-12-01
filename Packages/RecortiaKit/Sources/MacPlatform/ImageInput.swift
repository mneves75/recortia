import AppKit
import Darwin
import Domain
import Imaging

/// Bounded image input for Open and Paste (FR-03, IO-01). Returns raw bytes for the Imaging
/// decoder, which validates format, dimensions, and pixel budget.
public enum ImageInput {
    /// Reads a regular file of at most `ImportLimits.maxCompressedBytes`. The size is checked on
    /// the open descriptor before reading, and the read itself stops one byte past the limit, so a
    /// file that grows in between is still rejected without an unbounded allocation. The source is
    /// opened read-only and never modified. The open is non-blocking and does not follow a final
    /// symbolic link, so a FIFO or device is refused at once instead of blocking the caller.
    /// Only a file that starts with a PNG or JPEG signature is read past its first bytes.
    public static func readFile(at url: URL) throws(ImportError) -> Data {
        try readFile(at: url) { try $0.read(upToCount: $1) }
    }

    /// `read` reads up to a count of bytes from the open file, like `FileHandle.read(upToCount:)`.
    static func readFile(at url: URL, reading read: (FileHandle, Int) throws -> Data?) throws(ImportError) -> Data {
        guard url.isFileURL else { throw .unreadable }
        // The path pointer and `&info` are valid for their calls only; open(2) and fstat(2) keep neither.
        let descriptor = unsafe url.withUnsafeFileSystemRepresentation { path in
            unsafe path.map { unsafe open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw .unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            // Closing a read-only descriptor has no data to lose; a close error cannot change the result.
            try? handle.close()
        }

        var info = stat()
        guard unsafe fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .unreadable }
        // A regular file never blocks; clear O_NONBLOCK so reads behave normally.
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else { throw .unreadable }
        let limit = ImportLimits.maxCompressedBytes
        guard info.st_size >= 0, info.st_size <= off_t(limit) else { throw .tooManyBytes }

        let head: Data
        do {
            head = try read(handle, ImageSignature.length) ?? Data()
        } catch {
            throw .unreadable
        }
        guard ImageSignature.isSupported(head) else { throw .unsupportedFormat }
        let data: Data
        do {
            data = try head + (read(handle, limit + 1 - head.count) ?? Data())
        } catch {
            throw .unreadable
        }
        if ImportLimits.check(byteCount: data.count) != nil { throw .tooManyBytes }
        return data
    }

    /// Image data from `pasteboard`, preferring PNG, then JPEG. Called only for an explicit Paste
    /// or Open from Clipboard; nothing polls the pasteboard. Text, URLs, and file references are
    /// ignored: no file or network content is fetched.
    ///
    /// A TIFF-only clipboard is detected from its advertised pasteboard types and rejected as
    /// `.unsupportedFormat` without fetching the uncompressed TIFF payload into memory, so the
    /// user still gets the unsupported-format message instead of "no image on the clipboard".
    /// AppKit's `NSPasteboard.data(forType:)` has no streaming/bounded-read API for PNG or JPEG,
    /// so `ImportLimits` is enforced immediately on the returned buffer before decoding.
    @MainActor
    public static func readPasteboard(_ pasteboard: NSPasteboard) throws(ImportError) -> Data? {
        let supported: [NSPasteboard.PasteboardType] = [.png, NSPasteboard.PasteboardType("public.jpeg")]
        for type in supported {
            if let data = pasteboard.data(forType: type) {
                if ImportLimits.check(byteCount: data.count) != nil { throw .tooManyBytes }
                return data
            }
        }
        if pasteboard.types?.contains(.tiff) == true {
            throw .unsupportedFormat
        }
        return nil
    }
}
