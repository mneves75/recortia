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
    public let item: LibraryItem

    public init(originalRelativePath: String, trashedURL: URL, item: LibraryItem) {
        self.originalRelativePath = originalRelativePath
        self.trashedURL = trashedURL
        self.item = item
    }
}

/// Reversible record of one item moved between library folders (ADR-015 amendment).
public struct LibraryMoveRecord: Hashable, Sendable {
    /// Where the item was before the move, relative to the library root.
    public let fromRelativePath: String
    /// Where the item is after the move, relative to the library root.
    public let toRelativePath: String

    public init(fromRelativePath: String, toRelativePath: String) {
        self.fromRelativePath = fromRelativePath
        self.toRelativePath = toRelativePath
    }
}

/// One entry of the library's single, ordered Undo stack: a Trash batch or a move batch
/// (a manual Move or an Organize Now), undone together.
public enum LibraryUndoBatch: Hashable, Sendable {
    case trash([LibraryTrashUndoRecord])
    case move([LibraryMoveRecord])
}

/// One planned Organize Now move: an unfiled item and the app folder its index entry names.
public struct LibraryOrganizeMove: Hashable, Sendable, Identifiable {
    public var id: String { item.relativePath }
    public let item: LibraryItem
    public let folderName: String

    public init(item: LibraryItem, folderName: String) {
        self.item = item
        self.folderName = folderName
    }
}

/// The optional source-app index kept beside unfiled captures (`.recortia-library.json`, ADR-015 §3).
/// It maps a root-level file name to the sanitized display name of the app it was captured from,
/// so Organize Now can file it later. It never holds window titles, URLs or recognized text.
/// The file is untrusted input: `validated` keeps only entries whose name is a plain image file
/// name and whose app is already a sanitized folder name, up to `maxEntries`.
public struct LibraryIndex: Hashable, Sendable, Codable {
    public static let fileName = ".recortia-library.json"
    public static let maxBytes = 4 * 1024 * 1024
    public static let maxEntries = 10_000
    public static let currentVersion = 1
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]

    public var version: Int
    /// File name at the library root → sanitized source app name.
    public var sourceApps: [String: String]

    public init(sourceApps: [String: String] = [:]) {
        self.version = Self.currentVersion
        self.sourceApps = sourceApps
    }

    /// Whether `name` is a plain root-level image file name (no separators, dots or traversal).
    public static func isPlainImageFileName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), name.utf8.count <= 255,
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        return imageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// The entries a reader may trust, or an empty index for an unknown version.
    public func validated() -> LibraryIndex {
        guard version == Self.currentVersion else { return LibraryIndex() }
        var kept: [String: String] = [:]
        for (name, app) in sourceApps.sorted(by: { $0.key < $1.key }) {
            guard kept.count < Self.maxEntries else { break }
            guard Self.isPlainImageFileName(name), LibraryFolderNameSanitizer.sanitize(app) == app else { continue }
            kept[name] = app
        }
        return LibraryIndex(sourceApps: kept)
    }

    /// The Organize Now plan: every unfiled item whose index entry names an app folder.
    public func organizePlan(for items: [LibraryItem]) -> [LibraryOrganizeMove] {
        items.compactMap { item in
            guard item.folderName == nil, let app = sourceApps[item.filename] else { return nil }
            return LibraryOrganizeMove(item: item, folderName: app)
        }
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

/// Pure-Domain explicit state machine for the opt-in local library lifecycle and Trash/Undo stack
/// (ADR-015). Modeled 1:1 in `specs/tla/LibraryLifecycle.tla`.
public struct LibraryStateMachine: Hashable, Sendable {
    public static let defaultMaxUndoDepth = 20

    public private(set) var consentSealed: Bool
    public private(set) var libraryEnabled: Bool
    public private(set) var hasFolder: Bool
    public private(set) var maskingPending: Bool
    public private(set) var activeCount: Int
    public private(set) var trashedCount: Int
    public private(set) var undoDepth: Int
    public let maxUndoDepth: Int

    public init(
        consentSealed: Bool = false, libraryEnabled: Bool = false, hasFolder: Bool = false,
        maskingPending: Bool = false, activeCount: Int = 0, trashedCount: Int = 0, undoDepth: Int = 0,
        maxUndoDepth: Int = defaultMaxUndoDepth
    ) {
        self.consentSealed = consentSealed
        self.libraryEnabled = libraryEnabled && hasFolder && consentSealed
        self.hasFolder = hasFolder && consentSealed
        self.maskingPending = maskingPending
        self.activeCount = max(0, activeCount)
        self.trashedCount = max(0, trashedCount)
        self.maxUndoDepth = max(1, maxUndoDepth)
        self.undoDepth = min(max(0, undoDepth), min(self.trashedCount, self.maxUndoDepth))
    }

    /// Archiving a sanitized snapshot is admitted ONLY when consent is sealed, enabled, a folder is
    /// authorized, and automatic masking is not pending.
    public var canArchiveSnapshot: Bool {
        consentSealed && libraryEnabled && hasFolder && !maskingPending
    }

    public mutating func setFolderAuthorized(_ authorized: Bool, sealed: Bool) {
        consentSealed = sealed
        hasFolder = authorized && sealed
        if !hasFolder { libraryEnabled = false }
    }

    public mutating func setLibraryEnabled(_ enabled: Bool) {
        libraryEnabled = enabled && hasFolder && consentSealed
    }

    public mutating func setMaskingPending(_ pending: Bool) {
        maskingPending = pending
    }

    public mutating func dropUnverifiedConsent() {
        consentSealed = false
        libraryEnabled = false
        hasFolder = false
    }

    @discardableResult
    public mutating func archiveSanitizedSnapshot() -> Bool {
        guard canArchiveSnapshot else { return false }
        activeCount += 1
        return true
    }

    @discardableResult
    public mutating func trashOne() -> Bool {
        guard activeCount > 0 else { return false }
        activeCount -= 1
        trashedCount += 1
        undoDepth = min(undoDepth + 1, maxUndoDepth)
        return true
    }

    @discardableResult
    public mutating func undoTrashOne() -> Bool {
        guard undoDepth > 0, trashedCount > 0 else { return false }
        undoDepth -= 1
        trashedCount -= 1
        activeCount += 1
        return true
    }
}
