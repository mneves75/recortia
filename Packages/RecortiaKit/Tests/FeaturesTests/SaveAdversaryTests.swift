import CoreGraphics
import Domain
import Foundation
import MacPlatform
import Testing

@testable import Features

// Between the moment a person names a file and the moment it is written, everything can change: a setting,
// the format that Automatic takes, the files of other apps, another editor's save under the same name.
// The rules are about the folder alone: nothing that was there is replaced unless the person agreed to
// replace that very file, and a file holds what its name and the chosen format say.
@Suite("A save writes only what was asked, where it was asked")
@MainActor
struct SaveAdversaryTests {
    @Test("Only a file the person agreed to replace is replaced", arguments: 0..<4)
    func whateverChanges(group: Int) async throws {
        var counts: [String: Int] = [:]
        for seed in group * 100..<(group + 1) * 100 {
            let desk = Desk(seed: UInt64(seed) &+ 0x5A7E)
            for _ in 0..<12 {
                await desk.step()
                guard desk.broken.isEmpty else {
                    Issue.record("seed \(seed), \(desk.story.joined(separator: ", ")): \(desk.broken)")
                    return
                }
            }
            counts.merge(desk.counts, uniquingKeysWith: +)
        }
        // The rules say nothing when these never happen.
        for event in ["saved", "asked", "replaced", "asked again"] {
            #expect(counts[event, default: 0] > 5, "\(counts)")
        }
    }
}

/// Two editors that save into one folder, and everything else that touches it.
@MainActor
private final class Desk: FileSinkService, ExportService {
    private struct Save {
        let editor: Int
        let url: URL
        let format: ExportFormatChoice
        /// The file the person was asked about.
        var question: URL?
    }

    private static let folder = URL(filePath: "/tmp/recortia-tests/Desk", directoryHint: .isDirectory)
    private static let formats: [ExportFormat] = [.png, .jpeg(quality: 0.9), .heic(quality: 0.9)]

    private var random: SplitMix64
    private let settings = SettingsStore(storage: MemoryPreferenceStorage())
    private let sessions = [TestFixtures.session(), TestFixtures.session()]
    private lazy var coordinator = ExportCoordinator(
        exporter: self, clipboard: FakeClipboard(), files: self, drag: FakeDragSink(), printer: FakePrinter(),
        folders: FakeSaveFolders(), clock: ManualClock(), settings: settings, diagnostics: FakeDiagnostics())

    /// Who wrote each file.
    private var files: [URL: String] = [:]
    /// What Automatic takes now; it depends on the picture and on settings.
    private var automatic = ExportFormat.png
    private var questions: [Save] = []
    private var current: Save?
    private var agreed: URL?
    private var number = 0
    private(set) var story: [String] = []
    private(set) var broken: [String] = []
    private(set) var counts: [String: Int] = [:]

    init(seed: UInt64) { random = SplitMix64(seed: seed) }

    private func chance(_ one: Int) -> Bool { Int.random(in: 1...one, using: &random) == 1 }
    private func name() -> URL {
        Self.folder.appending(path: ["Shot.png", "Shot.jpg", "Shot.heic"][Int.random(in: 0..<3, using: &random)])
    }

    func step() async {
        meddle()
        if !questions.isEmpty, chance(2) {
            var save = questions.remove(at: Int.random(in: 0..<questions.count, using: &random))
            guard let asked = save.question, !chance(5) else { return }
            story.append("editor \(save.editor) agrees to \(asked.lastPathComponent)")
            save.question = nil
            await run(save, agreed: asked)
        } else if chance(4) {
            await runOptimized(editor: chance(2) ? 1 : 0)
        } else {
            // The panel gives a fixed format its extension; under Automatic it suggests a PNG.
            let format =
                chance(2) ? .automatic : ExportFormatChoice.fixed(Self.formats.randomElement(using: &random) ?? .png)
            let ending = if case .fixed(let one) = format { one.fileExtension } else { "png" }
            await run(
                Save(editor: chance(2) ? 1 : 0, url: Self.folder.appending(path: "Shot.\(ending)"), format: format),
                agreed: nil)
        }
    }

    /// What anyone else can do while a save is under way.
    private func meddle() {
        if chance(2) { automatic = Self.formats.randomElement(using: &random) ?? .png }
        if chance(3) {
            settings.update {
                $0.exportFormat = [.png, .jpeg, .heic, .automatic].randomElement(using: &random) ?? .png
            }
        }
        if chance(4) { files[name()] = "another app" }
        if chance(6) { files[name()] = nil }
    }

    private func run(_ save: Save, agreed: URL?) async {
        begin(save, agreed: agreed)
        let session = sessions[save.editor]
        let outcome = await coordinator.export(
            .save(to: save.url, format: save.format, replacing: agreed), session: session, currentSession: { session })
        if case .failed(.destinationExists(let name?)) = outcome {
            var question = save
            question.question = name
            questions.append(question)
            counts[agreed == nil ? "asked" : "asked again", default: 0] += 1
        }
        end(outcome)
    }

    private func runOptimized(editor: Int) async {
        let url = name(), session = sessions[editor]
        begin(Save(editor: editor, url: url, format: .automatic), agreed: nil)
        let outcome = await coordinator.saveOptimized(
            session,
            using: OptimizedSaveDialogs(
                chooseDestination: { _ in
                    self.meddle()
                    return url
                },
                confirmReplacement: { existing in
                    self.agreed = self.chance(4) ? nil : existing
                    self.meddle()
                    return self.agreed != nil
                }), currentSession: { session })
        end(outcome)
    }

    private func begin(_ save: Save, agreed: URL?) {
        number += 1
        (current, self.agreed) = (save, agreed)
        story.append("editor \(save.editor) saves \(save.url.lastPathComponent) as \(save.format)")
    }

    private func end(_ outcome: ExportOutcome) {
        let mine = files.filter { $0.value == "save \(number)" }.map(\.key)
        if case .saved(let url) = outcome {
            counts["saved", default: 0] += 1
            if mine != [url] { broken.append("it says \(url.lastPathComponent) is saved, and wrote \(mine)") }
        } else if !mine.isEmpty {
            broken.append("it wrote \(mine) and says \(outcome)")
        }
        current = nil
    }

    // MARK: What the coordinator uses

    func save(_ snapshot: ShareSnapshot, to url: URL, overwrite: Bool) async throws(SinkError) -> URL {
        meddle()
        if files[url] != nil {
            guard overwrite else { throw .destinationExists }
            if agreed != url {
                broken.append(
                    "\(url.lastPathComponent) is replaced, agreed was \(agreed?.lastPathComponent ?? "nothing")")
            }
            counts["replaced", default: 0] += 1
        }
        if snapshot.format.fileExtension != url.pathExtension {
            broken.append("\(url.lastPathComponent) holds \(snapshot.format)")
        }
        if case .fixed(let format)? = current?.format, format != snapshot.format {
            broken.append("\(format) was chosen, and \(snapshot.format) is written")
        }
        files[url] = "save \(number)"
        return url
    }

    func saveUnique(_ snapshot: ShareSnapshot, in folder: URL) async throws(SinkError) -> URL { folder }

    func makeSnapshot(of session: DocumentSession, options: ExportOptions, date: Date) async throws(ExportServiceError)
        -> ShareSnapshot
    {
        let format = if case .fixed(let one) = options.formatChoice { one } else { automatic }
        meddle()
        return ShareSnapshot(
            documentID: session.document.id, revision: session.revision, privacyEpoch: session.privacyEpoch,
            format: format, pixelSize: PixelSize(width: 8, height: 8), bytes: Data([1]),
            filename: options.filenameTemplate.name(for: date, format: format, timeZone: .gmt))
    }

    func makeSnapshot(
        ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
    ) async throws(ExportServiceError) -> ShareSnapshot { throw ExportServiceError(.renderFailed) }
}
