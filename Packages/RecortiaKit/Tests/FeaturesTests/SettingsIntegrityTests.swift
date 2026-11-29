import Domain
import Foundation
import Testing

@testable import Features

// Failure modes (audit: auto-export consent from unauthenticated preferences): Recortia is not
// sandboxed, so any same-user process can rewrite its preferences domain. Side-effect consent
// (automatic copy/save, the save folder, automatic scrolling) must then not survive a blob that
// Recortia did not seal: a missing seal, a wrong seal, a seal over other bytes, and an
// unavailable secret all fail closed, while harmless numeric settings still load.
@Suite("SettingsStore seals side-effect consent")
@MainActor
struct SettingsIntegrityTests {
    private func consenting() -> Preferences {
        var preferences = Preferences()
        preferences.autoCopy = true
        preferences.autoSave = true
        preferences.automaticScrollingEnabled = true
        preferences.preferredSaveFolderBookmark = Data([1, 2, 3])
        preferences.captureDelaySeconds = 3
        return preferences
    }

    private func expectConsentDropped(_ store: SettingsStore) {
        #expect(store.preferences.autoCopy == false)
        #expect(store.preferences.autoSave == false)
        #expect(store.preferences.automaticScrollingEnabled == false)
        #expect(store.preferences.preferredSaveFolderBookmark == nil)
        #expect(store.preferences.captureDelaySeconds == 3, "numeric settings still load")
        #expect(store.loadIssue == .unverifiedConsent)
    }

    @Test("A seal copied from other bytes does not verify")
    func mismatchedSeal() throws {
        let storage = MemoryPreferenceStorage()
        let integrity = FixedKeyPreferenceIntegrity()
        let store = SettingsStore(storage: storage, integrity: integrity)
        store.update { $0.captureDelaySeconds = 3 }
        storage.values[SettingsStore.storageKey] = try JSONEncoder().encode(consenting())
        expectConsentDropped(SettingsStore(storage: storage, integrity: integrity))
    }

    @Test("A seal from another secret does not verify")
    func foreignSecret() throws {
        let storage = MemoryPreferenceStorage()
        SettingsStore(storage: storage, integrity: FixedKeyPreferenceIntegrity(key: Data(repeating: 9, count: 32)))
            .update { $0 = consenting() }
        expectConsentDropped(SettingsStore(storage: storage, integrity: FixedKeyPreferenceIntegrity()))
    }

    @Test("A sealed blob written before the menu-bar and masking preferences existed keeps its consent")
    func sealedLegacyBlob() throws {
        let storage = MemoryPreferenceStorage()
        let integrity = FixedKeyPreferenceIntegrity()
        var preferences = consenting()
        preferences.githubUpload = GitHubUploadPreferences(
            destination: GitHubDestination(owner: "fixture", repository: "private-captures"), automatic: true)
        // What 0.12 sealed: the same settings without any menu-bar or masking key.
        let current = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any])
        let data = try JSONSerialization.data(
            withJSONObject: current.filter {
                !$0.key.localizedCaseInsensitiveContains("menuBar")
                    && !$0.key.localizedCaseInsensitiveContains("autoRedacts")
            })
        storage.values[SettingsStore.storageKey] = data
        storage.values[SettingsStore.sealKey] = integrity.seal(data)
        let loaded = SettingsStore(storage: storage, integrity: integrity)
        #expect(loaded.loadIssue == nil)
        #expect(loaded.preferences == preferences)
        #expect(loaded.preferences.keepsRunningInMenuBar)
        #expect(!loaded.preferences.autoRedactsSensitiveText)
    }

    @Test("Without the secret nothing is sealed and consent does not survive a relaunch")
    func unavailableSecret() {
        let storage = MemoryPreferenceStorage()
        let integrity = FixedKeyPreferenceIntegrity(available: false)
        let store = SettingsStore(storage: storage, integrity: integrity)
        store.update { $0 = consenting() }
        #expect(store.preferences.autoCopy, "the running session keeps what the user just chose")
        expectConsentDropped(SettingsStore(storage: storage, integrity: integrity))
    }

    @Test("Element snapping, diagnostics, and non-automatic GitHub destination require a verified seal")
    func newlyCoveredSideEffectsRequireSeal() throws {
        var snapping = Preferences()
        snapping.snapsToInterfaceElements = true
        let snapStorage = MemoryPreferenceStorage()
        snapStorage.values[SettingsStore.storageKey] = try JSONEncoder().encode(snapping)
        let snapStore = SettingsStore(storage: snapStorage, integrity: FixedKeyPreferenceIntegrity())
        #expect(snapStore.loadIssue == .unverifiedConsent)
        #expect(!snapStore.preferences.snapsToInterfaceElements)
        #expect(snapStore.preferences.snapsToInterfaceElementsChoice == nil)

        var diagnostics = Preferences()
        diagnostics.writesDiagnosticsFile = true
        let diagStorage = MemoryPreferenceStorage()
        diagStorage.values[SettingsStore.storageKey] = try JSONEncoder().encode(diagnostics)
        let diagStore = SettingsStore(storage: diagStorage, integrity: FixedKeyPreferenceIntegrity())
        #expect(diagStore.loadIssue == .unverifiedConsent)
        #expect(!diagStore.preferences.writesDiagnosticsFile)
        #expect(diagStore.preferences.writesDiagnosticsFileChoice == nil)

        var github = Preferences()
        github.githubUpload = GitHubUploadPreferences(
            destination: GitHubDestination(owner: "fixture", repository: "private-captures"), automatic: false)
        let ghStorage = MemoryPreferenceStorage()
        ghStorage.values[SettingsStore.storageKey] = try JSONEncoder().encode(github)
        let ghStore = SettingsStore(storage: ghStorage, integrity: FixedKeyPreferenceIntegrity())
        #expect(ghStore.loadIssue == .unverifiedConsent)
        #expect(ghStore.preferences.githubUpload == nil)
    }

    @Test("Tampered or stripped seal on non-side-effect downgrade triggers unverifiedConsent when active seal exists")
    func stealthDowngradeDetected() throws {
        final class ActiveSealIntegrity: PreferenceIntegrityService {
            private let inner = FixedKeyPreferenceIntegrity()
            var hasActiveSeal = false
            func seal(_ data: Data) -> Data? {
                hasActiveSeal = true
                return inner.seal(data)
            }
            func verify(_ data: Data, seal: Data) -> Bool { inner.verify(data, seal: seal) }
        }

        let storage = MemoryPreferenceStorage()
        let integrity = ActiveSealIntegrity()
        let store = SettingsStore(storage: storage, integrity: integrity)
        store.update { $0.autoRedactsSensitiveText = true }
        #expect(integrity.hasActiveSeal)
        #expect(storage.values[SettingsStore.sealKey] != nil)

        // Tamper autoRedactsSensitiveText -> false while leaving the stale seal behind.
        var tampered = store.preferences
        tampered.autoRedactsSensitiveText = false
        storage.values[SettingsStore.storageKey] = try JSONEncoder().encode(tampered)
        let staleSealLoaded = SettingsStore(storage: storage, integrity: integrity)
        #expect(staleSealLoaded.loadIssue == .unverifiedConsent)

        // Strip the seal completely while Keychain still holds an active seal generation > 0.
        storage.values[SettingsStore.sealKey] = nil
        let strippedSealLoaded = SettingsStore(storage: storage, integrity: integrity)
        #expect(strippedSealLoaded.loadIssue == .unverifiedConsent)

        // Delete the preference blob itself while Keychain still holds an active seal (residual SEC-18).
        storage.values[SettingsStore.storageKey] = nil
        let deletedBlobWithActiveSeal = SettingsStore(storage: storage, integrity: integrity)
        #expect(deletedBlobWithActiveSeal.loadIssue == .unverifiedConsent)
        #expect(deletedBlobWithActiveSeal.preferences == Preferences())

        // Delete the preference blob while a stale seal remains even without Keychain active-seal flag.
        let orphanSealStorage = MemoryPreferenceStorage()
        orphanSealStorage.values[SettingsStore.sealKey] = Data([1, 2, 3])
        let orphanSealLoaded = SettingsStore(storage: orphanSealStorage, integrity: ActiveSealIntegrity())
        #expect(orphanSealLoaded.loadIssue == .unverifiedConsent)

        // Fresh install (no blob, no seal, no active seal) still loads cleanly.
        let freshInstall = SettingsStore(storage: MemoryPreferenceStorage(), integrity: ActiveSealIntegrity())
        #expect(freshInstall.loadIssue == nil)

        // Fresh unsealed legacy blob with no active seal still loads cleanly.
        let legacyStorage = MemoryPreferenceStorage()
        legacyStorage.values[SettingsStore.storageKey] = try JSONEncoder().encode(tampered)
        let freshIntegrity = ActiveSealIntegrity()
        let legacyLoaded = SettingsStore(storage: legacyStorage, integrity: freshIntegrity)
        #expect(legacyLoaded.loadIssue == nil)
    }

}
