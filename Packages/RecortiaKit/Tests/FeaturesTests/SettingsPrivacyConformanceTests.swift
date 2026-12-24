import Domain
import Foundation
import Testing

@testable import Features

@Suite("SettingsStore follows SettingsPrivacy.tla (PRV-02)")
@MainActor
struct SettingsPrivacyConformanceTests {
    @Test("Whatever happens to the settings file is a step of the spec")
    func everyMoveFollowsTheSpec() async throws {
        try await SpecTrace.explore(
            SettingsRun(), against: "SettingsPrivacy",
            actions: ["Launch", "Quit", "Edit", "ChooseMasking", "Reset", "Tamper", "LoseSecret"])
    }
}

/// Recortia opening, changing and closing its settings, while another program writes the same file.
@MainActor
private final class SettingsRun: SpecSystem {
    enum Move: Hashable {
        case launch, quit, reset, loseSecret
        case edit(grants: Bool), chooseMasking(Bool)
        case tamper(String, masks: Bool, grants: Bool, isSealed: Bool)
    }

    private let storage = MemoryPreferenceStorage()
    private let keychain = NewestSealOnly()
    private var store: SettingsStore?

    private var data: Data? { storage.values[SettingsStore.storageKey] }

    private var stored: Preferences? { data.flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } }

    private var file: [String: AnyHashable] {
        let fields = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let stored = stored
        let isOurs = stored?.schemaVersion == Preferences.currentSchemaVersion
        let seal = storage.values[SettingsStore.sealKey]
        return [
            "kind": data == nil ? "missing" : fields == nil ? "damaged" : isOurs ? "ours" : "newer",
            "masks": isOurs && stored?.autoRedactsSensitiveText == true, "grants": isOurs && stored?.autoCopy == true,
            "seal": seal.map { keychain.verify(data ?? Data(), seal: $0) ? "valid" : "wrong" } ?? "none",
        ]
    }

    var state: [String: AnyHashable] {
        var isNewer = false
        if case .unsupportedSchema = store?.loadIssue { isNewer = true }
        return [
            "file": file, "sealMade": keychain.hasActiveSeal,
            "app": [
                "open": store != nil, "newer": isNewer, "masks": store?.preferences.autoRedactsSensitiveText == true,
                "grants": store?.preferences.autoCopy == true, "doubt": store?.doubtsMasking == true,
            ],
        ]
    }

    /// "Off" and "not chosen yet" look the same.
    var place: AnyHashable {
        [state, store?.preferences.autoRedactsSensitiveTextChoice, stored?.autoRedactsSensitiveTextChoice]
            as [AnyHashable?]
    }

    var moves: [Move] {
        var moves: [Move] = [.launch, .loseSecret]
        if store != nil {
            moves += [.quit, .reset]
            for on in [true, false] { moves += [.edit(grants: on), .chooseMasking(on)] }
        }
        for isSealed in [true, false] {
            // An open app does not read the file, so two that it would act on are enough then.
            if store == nil {
                moves += ["missing", "damaged", "newer"].map {
                    .tamper($0, masks: false, grants: false, isSealed: isSealed)
                }
            }
            for (masks, grants) in [(true, true), (true, false), (false, true), (false, false)]
            where store == nil || (!masks && grants) {
                moves.append(.tamper("ours", masks: masks, grants: grants, isSealed: isSealed))
            }
        }
        return moves
    }

    func make(_ move: Move) throws -> [SpecStep] {
        let writes = storage.writeCount
        switch move {
        case .launch:
            store = SettingsStore(storage: storage, integrity: keychain, encodesHEIC: true)
            try #require(storage.writeCount == writes, "a launch must not write")
            return [SpecStep("Launch")]
        case .quit:
            store = nil
            return [SpecStep("Quit")]
        case .reset:
            store?.resetToDefaults()
            return [SpecStep("Reset")]
        case .loseSecret:
            keychain.lose()
            return [SpecStep("LoseSecret")]
        case .edit(let grants):
            let isNew = store?.preferences.autoCopy != grants
            store?.update { $0.autoCopy = grants }
            return isNew ? [SpecStep("Edit", grants)] : []
        case .chooseMasking(let on):
            let isNew = store?.doubtsMasking == true || store?.preferences.autoRedactsSensitiveTextChoice != on
            store?.setAutoRedactsSensitiveText(on)
            return isNew ? [SpecStep("ChooseMasking", on)] : []
        case .tamper(let kind, let masks, let grants, let isSealed):
            var preferences = Preferences()
            preferences.autoRedactsSensitiveText = masks
            preferences.autoCopy = grants
            if kind == "newer" { preferences.schemaVersion = Preferences.currentSchemaVersion + 1 }
            storage.values[SettingsStore.storageKey] =
                switch kind {
                case "missing": nil
                case "damaged": Data("{".utf8)
                default: try JSONEncoder().encode(preferences)
                }
            storage.values[SettingsStore.sealKey] = isSealed ? Data([0]) : nil
            return [SpecStep("Tamper")]
        }
    }
}

/// Like the Keychain's secret and counter: it remembers that it sealed, and only its newest seal passes.
@MainActor
private final class NewestSealOnly: PreferenceIntegrityService {
    private var newest: (seal: Data, data: Data)?
    private var count = 0

    var hasActiveSeal: Bool { newest != nil }

    func lose() { newest = nil }

    func seal(_ data: Data) -> Data? {
        count += 1
        let seal = Data("seal \(count)".utf8)
        newest = (seal, data)
        return seal
    }
    func verify(_ data: Data, seal: Data) -> Bool { newest.map { $0.seal == seal && $0.data == data } ?? false }
}
