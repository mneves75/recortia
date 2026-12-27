import Foundation

/// One sanitized capture stored in the opt-in local library (ADR-015).
/// Never holds raw unredacted source pixels or window titles.
public struct LibraryItem: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    /// Path relative to the user's chosen library root (e.g. `"Safari/Recortia-2026-12-02-164500.png"`).
    public let relativePath: String
    public let filename: String
    /// Optional single-level app subfolder name; nil when unfiled at library root.
    public let folderName: String?
    public let createdAt: Date
    public let byteCount: Int64

    public init(
        id: UUID = UUID(), relativePath: String, filename: String, folderName: String?, createdAt: Date,
        byteCount: Int64
    ) {
        self.id = id
        self.relativePath = relativePath
        self.filename = filename
        self.folderName = folderName
        self.createdAt = createdAt
        self.byteCount = byteCount
    }
}

/// Summary of one folder inside the local library.
public struct LibraryFolderSummary: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let count: Int
    public let latestDate: Date

    public init(name: String, count: Int, latestDate: Date) {
        self.name = name
        self.count = count
        self.latestDate = latestDate
    }
}

/// Age thresholds for Trash-first cleanup (ADR-015).
public enum LibraryCleanupAge: Int, CaseIterable, Hashable, Sendable {
    case sevenDays = 7
    case thirtyDays = 30

    public func cutoffDate(relativeTo now: Date) -> Date {
        now.addingTimeInterval(-Double(rawValue) * 86_400)
    }
}

/// Display layout for the local library window.
public enum LibraryViewMode: String, CaseIterable, Hashable, Sendable {
    case grid
    case list
}

/// Reversible record of one item moved to the macOS Trash via `FileManager.trashItem`.
public struct LibraryTrashUndoRecord: Hashable, Sendable {
    public let originalRelativePath: String
    public let trashedURL: URL
    /// Moving a file to the Trash keeps it; another file that gets the same name there has its own.
    public let inode: UInt64
    public let item: LibraryItem

    public init(originalRelativePath: String, trashedURL: URL, inode: UInt64, item: LibraryItem) {
        self.originalRelativePath = originalRelativePath
        self.trashedURL = trashedURL
        self.inode = inode
        self.item = item
    }
}

/// Sanitizes application names into safe single-level subfolder names for the local library.
/// Rejects path traversal (`.`, `..`), dotfiles, path separators, control characters, and empty strings.
public enum LibraryFolderNameSanitizer {
    public static let maxUTF8Bytes = 64

    public static func sanitize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let disallowed = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/\\:"))
        let cleaned = raw.unicodeScalars.filter { !disallowed.contains($0) }
        var name = String(String.UnicodeScalarView(cleaned))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading dots so dotfiles, ".", and ".." can never be created.
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        if name.utf8.count > maxUTF8Bytes {
            var truncated = ""
            for ch in name {
                let next = truncated + String(ch)
                if next.utf8.count > maxUTF8Bytes { break }
                truncated = next
            }
            name = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !name.isEmpty, !name.hasPrefix(".") else { return nil }
        return name
    }
}
