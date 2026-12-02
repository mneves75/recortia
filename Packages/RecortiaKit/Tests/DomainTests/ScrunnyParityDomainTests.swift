import Domain
import Foundation
import Testing

@Suite("Scrunny parity & ADR-015 domain invariants")
struct ScrunnyParityDomainTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test("Preferences: local library consent is sealed under grantsSideEffects and cleared fail-closed")
    func localLibraryConsentSealing() {
        var prefs = Preferences()
        #expect(!prefs.grantsSideEffects)
        #expect(!prefs.keepsLocalLibrary)
        #expect(prefs.appAppearance == .system)
        #expect(!prefs.alwaysShowsInDock)

        prefs.libraryFolderBookmark = Data([0x01, 0x02, 0x03])
        #expect(prefs.grantsSideEffects)

        prefs.keepsLocalLibrary = true
        #expect(prefs.grantsSideEffects)

        let stripped = prefs.withoutSideEffectConsent
        #expect(!stripped.grantsSideEffects)
        #expect(!stripped.keepsLocalLibrary)
        #expect(stripped.libraryFolderBookmark == nil)
    }

    @Test("Preferences: legacy v0.18 JSON decodes with safe defaults for new fields")
    func legacyPreferencesDecode() throws {
        let json = """
            {"schemaVersion":2,"hasCompletedOnboarding":true,"captureDelaySeconds":0,"captureShowsCursor":false,"captureIncludesWindowShadow":true,"autoCopy":false,"autoSave":false,"launchAtLogin":false,"updateChecksEnabled":false,"automaticScrollingEnabled":false,"defaultExportFormat":"png","jpegQuality":0.9,"defaultExportScale":1,"ocrTextMode":"preserveLineBreaks","pinDefaultOpacity":1}
            """
        let decoded = try JSONDecoder().decode(Preferences.self, from: Data(json.utf8))
        #expect(decoded.appAppearance == .system)
        #expect(!decoded.alwaysShowsInDock)
        #expect(!decoded.keepsLocalLibrary)
        #expect(decoded.libraryFolderBookmark == nil)
        #expect(decoded.libraryOrganizesByApp)
    }

    @Test(
        "Presentation: 4:3 aspect, centered placement omits Codable key, and image background is excluded from saved defaults"
    )
    func framingAspectPlacementAndSavedValidation() throws {
        #expect(FramingAspect.landscape4x3.ratio?.width == 4)
        #expect(FramingAspect.landscape4x3.ratio?.height == 3)

        let plain = Presentation(background: .solid(.black), padding: 24)
        let data = try JSONEncoder().encode(plain)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("placement"))
        #expect(plain.validSavedFraming != nil)

        var withBleed = plain
        withBleed.placement = FramingPlacement.Preset.bleedRight.placement
        #expect(withBleed.validSavedFraming != nil)
        let bleedData = try JSONEncoder().encode(withBleed)
        let decoded = try JSONDecoder().decode(Presentation.self, from: bleedData)
        #expect(decoded.placement == withBleed.placement)

        var invalidPlacement = plain
        invalidPlacement.placement = FramingPlacement(offsetX: .nan, offsetY: 0, scale: 1)
        #expect(invalidPlacement.validSavedFraming == nil)

        let imageBg = Presentation(background: .image(AssetID()), padding: 16)
        #expect(imageBg.validSavedFraming == nil)
    }

    @Test("Property: CarouselSlicePlan partitions every valid width with zero gaps, zero overlaps, and <=1px spread")
    func carouselSlicePlanProperty() {
        var rng = SplitMix64(state: 0x5C80_0117_2026_1202)
        for _ in 0..<500 {
            let width = Int(rng.next() % 10_000) + 2
            let height = Int(rng.next() % 4_000) + 1
            let count = Int(rng.next() % 3) + 2
            let size = PixelSize(width: width, height: height)
            if width < count {
                #expect(CarouselSlicePlan.horizontal(for: size, count: count) == nil)
                continue
            }
            let plan = CarouselSlicePlan.horizontal(for: size, count: count)
            #expect(plan != nil)
            guard let plan else { continue }
            #expect(plan.slices.count == count)
            #expect(plan.slices.first?.x == 0)
            var cursor = 0
            var minW = Int.max
            var maxW = 0
            for slice in plan.slices {
                #expect(slice.x == cursor)
                #expect(slice.y == 0)
                #expect(slice.height == height)
                #expect(slice.width >= 1)
                cursor += slice.width
                minW = min(minW, slice.width)
                maxW = max(maxW, slice.width)
            }
            #expect(cursor == width)
            #expect(maxW - minW <= 1)
        }
        #expect(CarouselSlicePlan.horizontal(for: PixelSize(width: 100, height: 100), count: 1) == nil)
        #expect(CarouselSlicePlan.horizontal(for: PixelSize(width: 100, height: 100), count: 5) == nil)
        #expect(CarouselSlicePlan.horizontal(for: PixelSize(width: 100, height: 0), count: 2) == nil)
    }

    @Test("Property: LibraryFolderNameSanitizer rejects traversal, dotfiles, control chars, and bounds UTF-8 length")
    func folderNameSanitizerAdversarial() {
        let hostile: [String?] = [nil, "", "   ", ".", "..", "...", ".git", "/etc/passwd", "../secret", "a\0b\nc"]
        for sample in hostile {
            if let sanitized = LibraryFolderNameSanitizer.sanitize(sample) {
                #expect(!sanitized.hasPrefix("."))
                #expect(!sanitized.contains("/"))
                #expect(!sanitized.contains("\\"))
                #expect(!sanitized.contains(":"))
                #expect(sanitized != "." && sanitized != "..")
                #expect(sanitized.utf8.count <= LibraryFolderNameSanitizer.maxUTF8Bytes)
            }
        }
        #expect(LibraryFolderNameSanitizer.sanitize(".") == nil)
        #expect(LibraryFolderNameSanitizer.sanitize("..") == nil)
        #expect(LibraryFolderNameSanitizer.sanitize("   ") == nil)
        #expect(LibraryFolderNameSanitizer.sanitize("Safari") == "Safari")
        let longName = String(repeating: "é", count: 80)
        let truncated = LibraryFolderNameSanitizer.sanitize(longName)
        #expect(truncated != nil)
        #expect((truncated?.utf8.count ?? 999) <= LibraryFolderNameSanitizer.maxUTF8Bytes)
    }

    @Test("Property: LibraryStateMachine preserves sealed-consent and trash/undo invariants across random transitions")
    func libraryStateMachineInvariants() {
        var rng = SplitMix64(state: 0x0A15_0015_2026_1202)
        var sm = LibraryStateMachine(maxUndoDepth: 4)
        for _ in 0..<1_000 {
            let op = rng.next() % 7
            let prevTotal = sm.activeCount + sm.trashedCount
            switch op {
            case 0: sm.setFolderAuthorized((rng.next() & 1) == 1, sealed: (rng.next() & 1) == 1)
            case 1: sm.setLibraryEnabled((rng.next() & 1) == 1)
            case 2: sm.setMaskingPending((rng.next() & 1) == 1)
            case 3: sm.dropUnverifiedConsent()
            case 4:
                let allowed = sm.canArchiveSnapshot
                let archived = sm.archiveSanitizedSnapshot()
                #expect(archived == allowed)
            case 5:
                let trashed = sm.trashOne()
                if trashed { #expect(sm.activeCount + sm.trashedCount == prevTotal) }
            default:
                let undone = sm.undoTrashOne()
                if undone { #expect(sm.activeCount + sm.trashedCount == prevTotal) }
            }
            if sm.libraryEnabled {
                #expect(sm.consentSealed && sm.hasFolder)
            }
            #expect(sm.undoDepth <= sm.trashedCount)
            #expect(sm.undoDepth <= sm.maxUndoDepth)
            #expect(sm.activeCount >= 0 && sm.trashedCount >= 0)
        }
    }
}
