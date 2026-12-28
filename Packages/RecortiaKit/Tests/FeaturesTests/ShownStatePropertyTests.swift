import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Testing

@testable import Features

/// What the app shows about itself and about the Mac is what is so now, also when something else changed it.
@Suite("What is shown is what is so")
@MainActor
struct ShownStatePropertyTests {
    @Test("A preview keeps the shape of the capture, is whole, and is larger than the thumbnail where it can be")
    func previewSize() {
        var random = SplitMix64(seed: 0x51E)
        for _ in 0..<20_000 {
            func side(_ range: ClosedRange<Int>) -> CGFloat { CGFloat(Int.random(in: range, using: &random)) }
            let image = CGSize(
                width: side(Bool.random(using: &random) ? 1...60 : 1...12_000),
                height: side(Bool.random(using: &random) ? 1...60 : 1...12_000))
            let room = CGSize(width: side(300...4_000), height: side(300...3_000))
            let backing = side(1...3)
            let small = CapturePreviewSize.thumbnail(of: image)
            let large = CapturePreviewSize.expanded(of: image, backingScale: backing, in: room)
            for (shown, bounds) in [(small, CapturePreviewSize.thumbnailBounds), (large, room)] {
                #expect(
                    abs(shown.width * image.height - shown.height * image.width) < 1e-6 * image.width * image.height,
                    "\(image) is shown as \(shown)")
                #expect(
                    shown.width <= bounds.width + 1e-6 && shown.height <= bounds.height + 1e-6,
                    "\(image) is shown as \(shown) in \(bounds)")
            }
            let fillsRoom = large.width > room.width - 1e-6 || large.height > room.height - 1e-6
            #expect(large.width > small.width || fillsRoom, "\(image) is opened as \(large), from \(small)")
            #expect(large.width >= image.width / backing - 1e-6 || fillsRoom, "\(image) lost pixels in \(large)")
        }
    }

    @Test("The login item is shown as macOS has it, with a warning only while it is not what was asked for")
    func loginItem() {
        var random = SplitMix64(seed: 0x106)
        let service = FakeLoginItem()
        let model = LoginItemModel(service: service)
        var asked: Bool?
        for _ in 0..<2_000 {
            switch Int.random(in: 0...3, using: &random) {
            case 0:
                service.error = nil
                asked = .random(using: &random)
                model.setEnabled(asked == true)
            case 1:
                // Such as when the person still has to allow it in System Settings.
                service.error = CocoaError(.featureUnsupported)
                asked = .random(using: &random)
                model.setEnabled(asked == true)
            case 2: service.isEnabled.toggle()
            default: break
            }
            model.refresh()
            #expect(model.isEnabled == service.isEnabled)
            if asked == service.isEnabled { #expect(!model.lastErrorOccurred, "a warning about what is so by now") }
        }
    }

    @Test("Updates are looked for in the background exactly while the setting is on")
    func backgroundUpdateChecks() {
        var random = SplitMix64(seed: 0x0BD)
        let updates = UpdaterModelTests.FakeUpdates()
        let settings = SettingsStore(storage: MemoryPreferenceStorage())
        let model = UpdaterModel(service: updates, settings: settings)
        model.start()
        for _ in 0..<50 {
            let isOn = Bool.random(using: &random)
            // In its own pane, or by a reset of all settings.
            if Bool.random(using: &random) {
                model.setChecksAutomatically(isOn)
            } else {
                settings.update { $0.checksForUpdatesAutomatically = isOn }
            }
            #expect(updates.mayCheckInBackground?() == isOn && model.checksAutomatically == isOn)
        }
    }

    /// Each setting that `withoutSideEffectConsent` turns off, as the notice in Settings names it.
    private static let names: [String: (en: String, pt: String)] = [
        "autoCopy": ("copy", "cópia"), "autoSave": ("save", "salvamento"),
        "automaticScrollingEnabled": ("scrolling", "rolagem"), "githubUpload": ("GitHub upload", "envio ao GitHub"),
        "checksForUpdatesAutomaticallyChoice": ("update checks", "verificações de atualização"),
        "snapsToInterfaceElementsChoice": ("element snapping", "ajuste a elementos"),
        "writesDiagnosticsFileChoice": ("diagnostics", "diagnóstico"),
        "keepsLocalLibraryChoice": ("the Library", "a Biblioteca"),
        "preferredSaveFolderBookmark": ("the save and Library folders", "as pastas de salvamento e da Biblioteca"),
        "libraryFolderBookmark": ("the save and Library folders", "as pastas de salvamento e da Biblioteca"),
    ]

    @Test("The notice about settings that could not be verified names every one that was turned off")
    func unverifiedSettingsAreNamed() throws {
        let decoder = try RandomDecoder(seed: 0x0FF, typesIn: "Packages/RecortiaKit/Sources/Domain")
        var turnedOff: Set<String> = []
        for _ in 0..<400 {
            let stored = try decoder.next(Preferences.self)
            let kept = stored.withoutSideEffectConsent
            #expect(!kept.grantsSideEffects)
            for (old, new) in zip(Mirror(reflecting: stored).children, Mirror(reflecting: kept).children)
            where "\(old.value)" != "\(new.value)" {
                turnedOff.insert(old.label ?? "")
            }
        }
        #expect(turnedOff == Set(Self.names.keys), "name each one here and in the notice")
        let catalog = try String(
            contentsOf: SwiftSource.file("RecortiaApp/Resources/Localizable.xcstrings"), encoding: .utf8)
        let en = try #require(catalog.firstMatch(of: #/"value": "([^"]*could not be verified[^"]*)"/#))
        let pt = try #require(catalog.firstMatch(of: #/"value": "([^"]*não puderam ser verificadas[^"]*)"/#))
        for (name, words) in Self.names {
            #expect(en.output.0.contains(words.en), "\(name) is not in the English notice")
            #expect(pt.output.0.contains(words.pt), "\(name) is not in the Portuguese notice")
        }
    }
}
