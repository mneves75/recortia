import Domain
import Foundation
import Imaging
import Observation

/// Preferences persisted as one versioned JSON blob (SPEC §7). Stores settings only: never
/// screenshots, OCR text, window titles, or any other content.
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

    public private(set) var preferences: Preferences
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
    /// True after loading an unverified preferences blob until the owner explicitly reviews
    /// automatic redaction or resets to defaults: fails closed on masking and prevents unrelated
    /// updates from sealing an unverified privacy downgrade.
    private var unverifiedPrivacyChoice = false

    public var autoRedactsSensitiveTextEffective: Bool {
        preferences.autoRedactsSensitiveText || unverifiedPrivacyChoice
    }

    public init(
        storage: any PreferenceStorage, integrity: any PreferenceIntegrityService,
        encodesHEIC: Bool? = nil
    ) {
        self.storage = storage
        self.integrity = integrity
        self.explicitEncodesHEIC = encodesHEIC
        let sealPresent = storage.preferenceData(forKey: Self.sealKey) != nil || integrity.hasActiveSeal
        let (loaded, issue) = Self.load(from: storage, integrity: integrity)
        preferences = loaded
        loadIssue = issue
        unverifiedPrivacyChoice = (issue == .unverifiedConsent) || (sealPresent && issue != nil)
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
        if updated.autoRedactsSensitiveTextChoice != preferences.autoRedactsSensitiveTextChoice {
            unverifiedPrivacyChoice = false
        }
        preferences = updated
        persist()
    }

    /// Records an explicit owner choice for automatic sensitive-text masking, clearing any
    /// fail-closed recovery override even when the underlying fallback value already matched.
    public func setAutoRedactsSensitiveText(_ enabled: Bool) {
        let wasUnverified = unverifiedPrivacyChoice
        var updated = preferences
        updated.autoRedactsSensitiveText = enabled
        updated = Self.sanitized(updated)
        guard wasUnverified || updated != preferences else { return }
        unverifiedPrivacyChoice = false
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
        preferences = Preferences()
        loadIssue = nil
        unverifiedPrivacyChoice = false
        persist()
    }

    private func persist() {
        // A blob from a newer Recortia stays untouched, so a downgrade never erases its settings.
        if case .unsupportedSchema = loadIssue { return }
        var toPersist = preferences
        if unverifiedPrivacyChoice {
            // Preserve fail-closed masking across restarts even if no active Keychain seal exists,
            // until the owner explicitly reviews automatic redaction or resets to defaults.
            toPersist.autoRedactsSensitiveText = true
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Sanitized preferences contain only finite numbers, so encoding cannot fail on floats;
        // should it fail anyway, the in-memory value stays authoritative for this session.
        guard let data = try? encoder.encode(toPersist) else { return }
        storage.setPreferenceData(data, forKey: Self.storageKey)
        // Never seal an unverified privacy choice through an unrelated routine update; keep the
        // seal cleared until the owner explicitly reviews automatic redaction or resets to defaults.
        if unverifiedPrivacyChoice {
            storage.setPreferenceData(nil, forKey: Self.sealKey)
            return
        }
        // Without the secret the blob stays unsealed: consent then lasts only this session.
        storage.setPreferenceData(integrity.seal(data), forKey: Self.sealKey)
    }

    private static func load(
        from storage: any PreferenceStorage, integrity: any PreferenceIntegrityService
    ) -> (Preferences, LoadIssue?) {
        let storedSeal = storage.preferenceData(forKey: sealKey)
        guard let data = storage.preferenceData(forKey: storageKey) else {
            let issue: LoadIssue? = (storedSeal != nil || integrity.hasActiveSeal) ? .unverifiedConsent : nil
            return (Preferences(), issue)
        }
        let decoder = JSONDecoder()
        let decoded: Preferences
        do {
            decoded = try decoder.decode(Preferences.self, from: data)
        } catch {
            if let schema = try? decoder.decode(StoredSchema.self, from: data),
                schema.schemaVersion > Preferences.currentSchemaVersion
            {
                return (Preferences(), .unsupportedSchema(schema.schemaVersion))
            }
            return (Preferences(), .corrupted)
        }
        guard decoded.schemaVersion <= Preferences.currentSchemaVersion else {
            return (Preferences(), .unsupportedSchema(decoded.schemaVersion))
        }
        let sealed = storedSeal.map { integrity.verify(data, seal: $0) } ?? false
        if !sealed && (decoded.grantsSideEffects || storedSeal != nil || integrity.hasActiveSeal) {
            return (sanitized(decoded.withoutSideEffectConsent), .unverifiedConsent)
        }
        return (sanitized(decoded), nil)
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
        return output
    }

    /// The full form of a BCP 47 language identifier made of ASCII letters, digits, `-` and `_`,
    /// at most 64 characters; nil for anything else.
    private static func languageIdentifier(_ text: String) -> String? {
        guard (1...64).contains(text.count),
            text.unicodeScalars.allSatisfy({
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0))
            })
        else { return nil }
        return Locale.Language(identifier: text).maximalIdentifier
    }
}
