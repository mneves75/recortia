import Domain
import Foundation
import Imaging
import Observation

/// Preferences persisted as one versioned JSON blob (SPEC §7). Stores settings only: never
/// screenshots, OCR text, window titles, or any other content. `specs/tla/SettingsPrivacy.tla`
/// describes what it believes of a file that another program can change.
@MainActor
@Observable
public final class SettingsStore {
    public enum LoadIssue: Hashable, Sendable {
        /// Stored bytes could not be decoded; defaults are used and the bytes are left untouched.
        case corrupted
        /// Written by a newer Recortia; defaults are used rather than misreading it.
        case unsupportedSchema(Int)
        /// The blob grants side-effect consent but Recortia did not seal it; that consent was
        /// dropped and every other setting loaded.
        case unverifiedConsent
    }

    static let storageKey = "RecortiaPreferences"
    static let sealKey = "RecortiaPreferencesSeal"
    public static let opacityRange: ClosedRange<Double> = 0.2...1

    public struct MenuBarIconState: Equatable, Sendable {
        public let isVisible: Bool
        public let revision: UInt64
    }

    public private(set) var preferences: Preferences {
        didSet {
            guard oldValue.keepsLocalLibrary else { return }
            if !preferences.keepsLocalLibrary || preferences.libraryFolderBookmark != oldValue.libraryFolderBookmark {
                onLibraryWithdrawn?()
            }
        }
    }
    /// Runs in the same turn as a change that turns the Library off or moves it, so a copy waiting
    /// to be written off the main actor stops at once (ADR-015).
    @ObservationIgnored var onLibraryWithdrawn: (() -> Void)?
    /// Observable snapshot updated synchronously only when `preferences.showsMenuBarIcon` changes
    /// or preferences reset, so AppKit KVO observers never wake on unrelated settings edits.
    public private(set) var menuBarIconState: MenuBarIconState
    public var menuBarIconRevision: UInt64 { menuBarIconState.revision }
    public private(set) var loadIssue: LoadIssue?
    /// Session-only identity: restoring the same settings cannot revive a revoked upload.
    public private(set) var githubUploadConsentID = UUID()
    /// Session-only count of the person's save-folder choices (choose, clear, or the folder asked
    /// for when turning automatic save on). A renewed bookmark for the same folder does not count,
    /// so an automatic save can tell a new choice from a moved or unreachable planned folder.
    @ObservationIgnored var saveFolderSelection = 0

    /// Whether this Mac encodes HEIC; without it, HEIC is not offered and a stored HEIC choice
    /// exports PNG (B-9a). Probed lazily (or prewarmed off-main after launch) so launch never
    /// blocks on ImageIO destination enumeration.
    public var encodesHEIC: Bool {
        if let explicitEncodesHEIC { return explicitEncodesHEIC }
        if let cachedEncodesHEIC { return cachedEncodesHEIC }
        let supported = ExportCapabilities.encodesHEIC
        cachedEncodesHEIC = supported
        return supported
    }

    @ObservationIgnored private let explicitEncodesHEIC: Bool?
    @ObservationIgnored private var cachedEncodesHEIC: Bool?
    @ObservationIgnored private let storage: any PreferenceStorage
    @ObservationIgnored private let integrity: any PreferenceIntegrityService
    /// The stored masking choice cannot be trusted: masking counts as on until the person decides.
    private(set) var doubtsMasking: Bool

    public var autoRedactsSensitiveTextEffective: Bool { preferences.autoRedactsSensitiveText || doubtsMasking }

    public init(
        storage: any PreferenceStorage, integrity: any PreferenceIntegrityService,
        encodesHEIC: Bool? = nil
    ) {
        self.storage = storage
        self.integrity = integrity
        self.explicitEncodesHEIC = encodesHEIC
        let (loaded, issue, isDoubtful) = Self.load(from: storage, integrity: integrity)
        preferences = loaded
        loadIssue = issue
        doubtsMasking = isDoubtful
        menuBarIconState = MenuBarIconState(isVisible: loaded.showsMenuBarIcon, revision: 0)
    }

    /// Prewarms the ImageIO HEIC capability probe off the main actor after launch completes.
    public func prewarmExportCapabilities() {
        guard explicitEncodesHEIC == nil, cachedEncodesHEIC == nil else { return }
        Task(priority: .utility) { [weak self] in
            let supported = await Self.probeEncodesHEIC()
            if let self, self.cachedEncodesHEIC == nil {
                self.cachedEncodesHEIC = supported
            }
        }
    }

    @concurrent
    private static func probeEncodesHEIC() async -> Bool {
        ExportCapabilities.encodesHEIC
    }

    /// The options every export starts from (FR-07).
    public var exportOptions: ExportOptions { preferences.exportOptions(encodesHEIC: encodesHEIC) }

    public func update(_ change: (inout Preferences) -> Void) {
        var updated = preferences
        change(&updated)
        updated = Self.sanitized(updated)
        guard updated != preferences else { return }
        if updated.githubUpload != preferences.githubUpload { githubUploadConsentID = UUID() }
        if updated.showsMenuBarIcon != preferences.showsMenuBarIcon {
            menuBarIconState = MenuBarIconState(
                isVisible: updated.showsMenuBarIcon, revision: menuBarIconState.revision &+ 1)
        }
        preferences = updated
        persist()
    }

    /// Records an explicit owner choice for automatic sensitive-text masking, clearing any
    /// fail-closed recovery override even when the underlying fallback value already matched.
    public func setAutoRedactsSensitiveText(_ enabled: Bool) {
        var updated = preferences
        updated.autoRedactsSensitiveText = enabled
        updated = Self.sanitized(updated)
        guard doubtsMasking || updated != preferences else { return }
        doubtsMasking = false
        preferences = updated
        persist()
    }

    /// Returns the primary recognition language to Automatic when this Mac's recognizer no longer
    /// reports it (FR-08). An empty list, a recognizer that reports nothing, changes nothing.
    public func forgetUnsupportedPrimaryRecognitionLanguage(supported: [Locale.Language]) {
        guard let primary = preferences.primaryRecognitionLanguage, !supported.isEmpty,
            !supported.contains(where: { $0.maximalIdentifier == primary })
        else { return }
        update { $0.primaryRecognitionLanguage = nil }
    }

    /// Recognize English and Portuguese when available, with the selected primary language first.
    func recognitionLanguages(supported: [Locale.Language]) -> (languages: [Locale.Language], unavailable: [String]) {
        let preferredCodes = ["en", "pt"]
        let codes = Set(supported.compactMap { $0.languageCode?.identifier })
        let unavailable = preferredCodes.filter { !codes.contains($0) }
        let preferred = supported.filter { preferredCodes.contains($0.languageCode?.identifier ?? "") }
        let languages = preferred.isEmpty ? supported : preferred
        guard let primary = preferences.primaryRecognitionLanguage,
            let first = supported.first(where: { $0.maximalIdentifier == primary })
        else { return (languages, unavailable) }
        return ([first] + languages.filter { $0.maximalIdentifier != primary }, unavailable)
    }

    /// Shows or hides the menu-bar icon. Returns true only when this hides it for the first time,
    /// so the caller tells the person how to get back (open Recortia again).
    @discardableResult
    public func setShowsMenuBarIcon(_ shows: Bool) -> Bool {
        guard shows != preferences.showsMenuBarIcon else { return false }
        let explains = !shows && preferences.hasExplainedHiddenMenuBarIcon != true
        update {
            $0.showsMenuBarIcon = shows
            if explains { $0.hasExplainedHiddenMenuBarIcon = true }
        }
        return explains
    }

    /// An explicit reset is the one write allowed over a newer Recortia's blob.
    public func resetToDefaults() {
        githubUploadConsentID = UUID()
        saveFolderSelection += 1
        let defaults = Preferences()
        preferences = defaults
        menuBarIconState = MenuBarIconState(
            isVisible: defaults.showsMenuBarIcon, revision: menuBarIconState.revision &+ 1)
        loadIssue = nil
        doubtsMasking = false
        persist()
    }

    private func persist() {
        // A blob from a newer Recortia stays untouched, so a downgrade never erases its settings.
        if case .unsupportedSchema = loadIssue { return }
        var toPersist = preferences
        // Masking stays on across restarts, even if no active Keychain seal exists, until the
        // person explicitly reviews it or resets to defaults.
        if doubtsMasking { toPersist.autoRedactsSensitiveText = true }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Sanitized preferences contain only finite numbers, so encoding cannot fail on floats;
        // should it fail anyway, the in-memory value stays authoritative for this session.
        guard let data = try? encoder.encode(toPersist) else { return }
        storage.setPreferenceData(data, forKey: Self.storageKey)
        // An unrelated edit never seals a doubtful choice. Without the secret the blob stays
        // unsealed too: consent then lasts only this session.
        storage.setPreferenceData(doubtsMasking ? nil : integrity.seal(data), forKey: Self.sealKey)
    }

    private static func load(
        from storage: any PreferenceStorage, integrity: any PreferenceIntegrityService
    ) -> (Preferences, LoadIssue?, doubtsMasking: Bool) {
        let seal = storage.preferenceData(forKey: sealKey)
        let wasSealed = seal != nil || integrity.hasActiveSeal
        guard let data = storage.preferenceData(forKey: storageKey) else {
            return (Preferences(), wasSealed ? .unverifiedConsent : nil, wasSealed)
        }
        let decoder = JSONDecoder()
        // A newer Recortia's blob may not decode as these preferences at all.
        if let newer = try? decoder.decode(StoredSchema.self, from: data).schemaVersion,
            newer > Preferences.currentSchemaVersion
        {
            return (Preferences(), .unsupportedSchema(newer), wasSealed)
        }
        guard let stored = try? decoder.decode(Preferences.self, from: data) else {
            return (Preferences(), .corrupted, wasSealed)
        }
        let isSealed = seal.map { integrity.verify(data, seal: $0) } ?? false
        guard isSealed || !(stored.grantsSideEffects || wasSealed) else {
            return (sanitized(stored.withoutSideEffectConsent), .unverifiedConsent, true)
        }
        return (sanitized(stored), nil, false)
    }

    private struct StoredSchema: Decodable {
        let schemaVersion: Int
    }

    /// Clamps capture delay, finite JPEG quality and finite pin opacity; non-finite quality or
    /// opacity and an invalid export scale become defaults; an invalid window size and a malformed
    /// primary recognition language are discarded; a window background colour is made opaque; a
    /// saved framing outside the editor's ranges is discarded.
    public static func sanitized(_ input: Preferences) -> Preferences {
        let defaults = Preferences()
        var output = input
        output.schemaVersion = Preferences.currentSchemaVersion
        output.launchAtLogin = false
        output.captureDelaySeconds = CaptureRequest.clampedDelay(input.captureDelaySeconds)
        output.jpegQuality = input.jpegQuality.isFinite ? min(max(input.jpegQuality, 0), 1) : defaults.jpegQuality
        // Recortia 0.14 reads only PNG or JPEG in this key; the other choices have their own.
        switch input.defaultExportFormat {
        case .png, .jpeg: break
        case .automatic:
            output.defaultExportFormat = defaults.defaultExportFormat
            output.automaticExportFormatChoice = true
        case .heic:
            output.defaultExportFormat = defaults.defaultExportFormat
            if input.automaticExportFormatChoice != true { output.heicExportFormatChoice = true }
        }
        output.defaultExportScale =
            input.defaultExportScale.isFinite && ExportOptions.validScaleRange.contains(input.defaultExportScale)
            ? input.defaultExportScale : defaults.defaultExportScale
        output.pinDefaultOpacity =
            input.pinDefaultOpacity.isFinite
            ? min(max(input.pinDefaultOpacity, opacityRange.lowerBound), opacityRange.upperBound)
            : defaults.pinDefaultOpacity
        output.editorContentSize = input.editorContentSize.flatMap(EditorWindowSizing.rememberable)
        output.primaryRecognitionLanguage = input.primaryRecognitionLanguage.flatMap(languageIdentifier)
        if case .solid(let color) = input.windowCaptureBackground {
            output.windowCaptureBackground = .solid(color.withAlpha(255))
        }
        output.defaultFraming = input.defaultFraming?.validSavedFraming
        if input.framingRecipes?.entries.isEmpty == true { output.framingRecipes = nil }
        // Automatic saving writes only to a folder the person chose; without one it is off.
        if input.preferredSaveFolderBookmark == nil { output.autoSave = false }
        // Opt-in local library writes only to a folder the person chose (ADR-015).
        if input.libraryFolderBookmark == nil { output.keepsLocalLibrary = false }
        return output
    }

    /// The full form of a BCP 47 language identifier made of ASCII letters, digits, `-` and `_`,
    /// at most 64 characters; nil for anything else, and when no language is known by that name.
    private static func languageIdentifier(_ text: String) -> String? {
        guard (1...64).contains(text.count),
            text.unicodeScalars.allSatisfy({
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0))
            })
        else { return nil }
        let language = Locale.Language(identifier: text).maximalIdentifier
        return language.hasPrefix("und") ? nil : language
    }
}
