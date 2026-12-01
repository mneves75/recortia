import Foundation

/// Domain representation of preference-load issues for `SettingsPrivacyStateMachine`.
public enum SettingsPrivacyLoadIssue: Hashable, Sendable {
    case corrupted
    case unsupportedSchema(Int)
    case unverifiedConsent
}

/// Decoded classification of the persisted preference blob on startup.
public enum SettingsLoadBlob: Hashable, Sendable {
    case missing
    case corrupted
    case unsupportedSchema(Int)
    case valid(grantsSideEffects: Bool, sealed: Bool, autoRedactsChoice: Bool?)
}

/// Persistence instruction produced after an in-memory settings mutation.
public enum SettingsPersistDirective: Hashable, Sendable {
    case skipWrite
    case write(forcedAutoRedacts: Bool, shouldSeal: Bool)
}

/// Explicit state/transition table for `SettingsStore` privacy, sealing, and recovery invariants.
///
/// Guarantees:
/// - Tampered, corrupted, missing-with-seal, or future-schema blobs fail closed to
///   `unverifiedPrivacyChoice == true` (`autoRedactsEffective == true`).
/// - Routine preference edits never clear `unverifiedPrivacyChoice` or reseal an unverified choice.
/// - Only explicit owner review (`applyExplicitAutoRedactsReview`) or `applyResetToDefaults` clears
///   the unverified privacy override.
/// - Future-schema blobs are never overwritten except on `applyResetToDefaults`.
public struct SettingsPrivacyStateMachine: Hashable, Sendable {
    public private(set) var loadIssue: SettingsPrivacyLoadIssue?
    public private(set) var unverifiedPrivacyChoice: Bool
    public private(set) var autoRedactsChoice: Bool?

    public init(blob: SettingsLoadBlob, sealPresent: Bool) {
        switch blob {
        case .missing:
            let issue: SettingsPrivacyLoadIssue? = sealPresent ? .unverifiedConsent : nil
            self.loadIssue = issue
            self.unverifiedPrivacyChoice = (issue == .unverifiedConsent)
            self.autoRedactsChoice = nil
        case .corrupted:
            self.loadIssue = .corrupted
            self.unverifiedPrivacyChoice = sealPresent
            self.autoRedactsChoice = nil
        case .unsupportedSchema(let version):
            self.loadIssue = .unsupportedSchema(version)
            self.unverifiedPrivacyChoice = sealPresent
            self.autoRedactsChoice = nil
        case .valid(let grantsSideEffects, let sealed, let autoRedactsChoice):
            let unverified = !sealed && (grantsSideEffects || sealPresent)
            self.loadIssue = unverified ? .unverifiedConsent : nil
            self.unverifiedPrivacyChoice = unverified
            self.autoRedactsChoice = autoRedactsChoice
        }
    }

    public var autoRedactsEffective: Bool {
        (autoRedactsChoice ?? false) || unverifiedPrivacyChoice
    }

    public var persistDirective: SettingsPersistDirective {
        if case .unsupportedSchema = loadIssue {
            return .skipWrite
        }
        return .write(forcedAutoRedacts: unverifiedPrivacyChoice, shouldSeal: !unverifiedPrivacyChoice)
    }

    public mutating func applyRoutineUpdate(autoRedactsChoice newChoice: Bool?) {
        // Routine updates never clear `unverifiedPrivacyChoice`; only explicit owner review
        // (`applyExplicitAutoRedactsReview`) or `applyResetToDefaults` may clear the override.
        if !unverifiedPrivacyChoice {
            autoRedactsChoice = newChoice
        }
    }

    @discardableResult
    public mutating func applyExplicitAutoRedactsReview(_ enabled: Bool, preferencesChanged: Bool) -> Bool {
        let wasUnverified = unverifiedPrivacyChoice
        guard wasUnverified || preferencesChanged else { return false }
        unverifiedPrivacyChoice = false
        autoRedactsChoice = enabled
        return true
    }

    public mutating func applyResetToDefaults() {
        loadIssue = nil
        unverifiedPrivacyChoice = false
        autoRedactsChoice = nil
    }
}
