import Domain
import Foundation
import Testing

@testable import Features

/// Rules for any settings a person can have, also those of an older or a newer Recortia.
@Suite("Whatever the settings are")
@MainActor
struct SettingsPropertyTests {
    private func anySettings(_ count: Int, seed: UInt64) throws -> [Preferences] {
        let decoder = try RandomDecoder(seed: seed, typesIn: "Packages/RecortiaKit/Sources/Domain")
        return try (0..<count).map { _ in SettingsStore.sanitized(try decoder.next(Preferences.self)) }
    }

    /// Each function that sets one choice, called with the choice as it is.
    private static let again: [String: @MainActor (SettingsStore) -> Void] = [
        "setAutoRedactsSensitiveText": { $0.setAutoRedactsSensitiveText($0.preferences.autoRedactsSensitiveText) },
        "setShowsMenuBarIcon": { $0.setShowsMenuBarIcon($0.preferences.showsMenuBarIcon) },
    ]
    /// After a doubt about the stored choice the person confirms it, and that is kept.
    private static let confirmed = ["autoRedactsSensitiveTextChoice"]

    @Test("A choice that is made again changes nothing, so a default stays a default")
    func sameChoiceAgain() throws {
        let source = try String(
            contentsOf: SwiftSource.file("Packages/RecortiaKit/Sources/Features/SettingsStore.swift"), encoding: .utf8)
        let setters = Set(source.matches(of: #/public func (set\w+)\(/#).map { String($0.output.1) })
        #expect(setters == Set(Self.again.keys), "say here how each one is called with the choice as it is")
        for settings in try anySettings(400, seed: 0xA6A1) {
            let store = SettingsStore(storage: MemoryPreferenceStorage())
            store.update { $0 = settings }
            let before = Mirror(reflecting: store.preferences).children
            for (name, choose) in Self.again {
                choose(store)
                let changes = zip(before, Mirror(reflecting: store.preferences).children)
                    .filter { "\($0.value)" != "\($1.value)" }.compactMap(\.0.label)
                #expect(Set(changes).isSubset(of: Self.confirmed), "\(name) changed \(changes)")
            }
        }
    }

    @Test("A copy in the Library is a PNG (ADR-015)")
    func libraryCopies() async throws {
        let harness = EditorHarness()
        var formats: Set<String> = []
        for settings in try anySettings(200, seed: 0x11B) {
            harness.settings.update { $0 = settings }
            let options = harness.export.exportOptions(for: .drag)
            formats.insert(options.format.fileExtension)
            let copy = try await harness.export.makeSanitizedSnapshot(for: harness.model.session, options: options)
            #expect(copy.format == .png && harness.exporter.lastOptions?.formatChoice == .fixed(.png))
        }
        #expect(formats.count > 1, "only \(formats) was tried")
    }
}
