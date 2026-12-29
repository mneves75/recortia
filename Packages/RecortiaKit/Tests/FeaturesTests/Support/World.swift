import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform
import Testing

@testable import Features

/// Every kind of work a person or a capture starts and that waits for something. A new `async` entry point
/// must be added here (`WorkInventoryTests`), and the compiler then asks what each event does to it.
enum Work: String, CaseIterable, CustomTestStringConvertible {
    case captureRegion, captureAfterDelay, captureAskingPermission, captureWindow, captureFrozenRegion
    case scrollManually, scrollAutomatically, acceptScroll
    case presentCapture, pinCapture, thumbnailTimeout
    case thumbnailPreview, thumbnailCopy, thumbnailCopyText, thumbnailDrag, thumbnailSave, thumbnailSaveOptimized
    case thumbnailPin
    case maskSensitiveText, editorAutomaticExports, editorAutomaticExportsInLine, editorCopy, editorSave,
        editorSaveToFolder, editorDrag
    case editorPrint, editorCarousel, editorPin, editorOutputPreview
    case recognizeText, decodeQR, redactTextOnly, snapHighlight, addImageLayer, setBackgroundImage
    case pinCopy, pinDrag, reopenPin, keepClosedCapture
    case importImage, openFiles
    case libraryCopy, libraryPDF, libraryStitch

    var testDescription: String { rawValue }
    fileprivate var usesLibraryFolder: Bool { self == .libraryPDF || self == .libraryStitch }
}

/// Every feature model of one running app, wired as the app wires them, over services that answer only
/// when the test says so.
@MainActor
final class World {
    let work: Work
    let gate = Gate()
    let effects = Effects()
    let services: HeldServices
    let settings = SettingsStore(storage: MemoryPreferenceStorage())
    let export: ExportCoordinator
    let pins: PinsModel
    let quickActions: QuickActionsModel
    let capture: CaptureCoordinator
    let scroll: ScrollSessionModel
    let importer: ImportCoordinator
    let closedCapture: ClosedCaptureSlot
    let library = LibraryModel()
    let unattended: UnattendedWork
    let environment: EditorEnvironment
    private(set) var editors: [EditorModel] = []
    /// The work, and whether it told the person about a failure.
    private(set) var running: [Task<Bool, Never>] = []
    private(set) var finished = 0
    /// What another editor exports at the same time. Its effect is not the work's.
    private var otherExport: Task<Void, Never>?
    /// What the work itself let out of the app or showed, in order.
    var leaks: [String] { effects.all.filter { otherExport == nil || $0 != "print panel shown" } }
    /// Nobody takes the next step any more.
    private(set) var isInterrupted = false

    let clock: HeldClock
    private static let folder = URL(filePath: "/tmp/recortia-tests", directoryHint: .isDirectory)
    private static let target = CaptureTarget.region(
        Rect(x: 2, y: 2, width: 20, height: 20), display: HeldServices.display)
    private static let upload = GitHubDestination(owner: "synthetic", repository: "private-fixtures")

    init(_ work: Work) {
        self.work = work
        services = HeldServices(gate: gate, effects: effects)
        clock = HeldClock(gate)
        export = ExportCoordinator(
            exporter: services, clipboard: services, files: services, drag: services, printer: services,
            folders: services, clock: clock, settings: settings, upload: services)
        pins = PinsModel(renderer: services, settings: settings, export: export)
        quickActions = QuickActionsModel(
            export: export, pins: pins, renderer: services, assets: services, folders: services,
            settings: settings, clock: clock, textRecognition: services, textClipboard: services)
        capture = CaptureCoordinator(
            capture: services, permission: services, assets: services, clock: clock, settings: settings,
            sound: services, elements: services)
        scroll = ScrollSessionModel(
            frames: services, stitcher: services, autoScroller: HeldScroller(gate, effects), accessibility: services,
            screenPermission: services, assets: services, clock: clock, settings: settings)
        importer = ImportCoordinator(input: services, assets: services, settings: settings)
        closedCapture = ClosedCaptureSlot(assets: services, clock: clock)
        unattended = UnattendedWork(
            capture: capture, scroll: scroll, quickActions: quickActions, export: export, pins: pins,
            library: library)
        environment = EditorEnvironment(
            renderer: services, export: export, folders: services, textRecognition: services, qrDecoder: services,
            sensitiveText: services, assets: services, input: services, pins: pins, textClipboard: services,
            links: services, settings: settings, clock: clock, imageImporter: importer.imageImporter)
        capture.onCaptured = { [effects] _ in effects.record("capture delivered") }
        scroll.onAccepted = { [effects] _, _ in effects.record("scrolling capture opened") }
        importer.onImported = { [effects] _, _, _ in effects.record("image opened") }
        settings.update {
            $0.quickActionsTimeoutSecondsChoice = work == .thumbnailTimeout ? 8 : 0
            $0.preferredSaveFolderBookmark = Data([1])
            $0.snapsToInterfaceElements = true
            $0.automaticScrollingEnabled = work == .scrollAutomatically
            $0.keepsLocalLibrary = true
            $0.libraryFolderBookmark = Data([2])
            guard [.presentCapture, .pinCapture, .editorAutomaticExports, .editorAutomaticExportsInLine].contains(work)
            else { return }
            $0.autoCopy = true
            $0.autoSave = true
            $0.githubUpload = GitHubUploadPreferences(destination: Self.upload, automatic: true)
        }
    }

    /// Ends what is still waiting, so that no test leaves tasks behind.
    func tearDown() async {
        isInterrupted = true
        for task in running { task.cancel() }
        otherExport?.cancel()
        for editor in editors { editor.close() }
        gate.open()
        while let call = gate.waiting.first {
            gate.answer(call)
            await drain(8)
        }
        await drain(8)
        if work.usesLibraryFolder { try? FileManager.default.removeItem(at: libraryFolder) }
    }

    // MARK: The work

    private var editor: EditorModel? { editors.last }
    private var session: DocumentSession { EditorFixtures.session(width: 80, height: 60) }

    /// Shows what the work starts from, with every service answering at once.
    func prepare() async {
        gate.open()
        switch work {
        case .captureRegion, .captureAfterDelay, .captureWindow, .captureFrozenRegion, .scrollManually,
            .scrollAutomatically, .presentCapture, .pinCapture, .importImage, .openFiles, .libraryCopy:
            break
        case .libraryPDF, .libraryStitch:
            await fillLibrary()
        case .captureAskingPermission:
            services.isGranted = false
        case .acceptScroll:
            _ = await scrollToReview()
            _ = await until { self.scroll.canAccept }
        case .thumbnailTimeout, .thumbnailPreview, .thumbnailCopy, .thumbnailCopyText, .thumbnailDrag, .thumbnailSave,
            .thumbnailSaveOptimized, .thumbnailPin:
            _ = await quickActions.present(session, after: export.automaticExportPlan())
        case .editorAutomaticExports, .editorAutomaticExportsInLine, .editorCopy, .editorSave, .editorSaveToFolder,
            .editorDrag, .editorPrint,
            .editorCarousel, .editorPin, .editorOutputPreview, .recognizeText, .decodeQR, .redactTextOnly,
            .snapHighlight, .addImageLayer, .setBackgroundImage:
            let model = EditorModel(session: session, environment: environment)
            editors.append(model)
            model.setViewportSize(Size(width: 400, height: 300), backingScale: 1)
            // An edit would make the automatic exports of the capture stale.
            guard ![.editorAutomaticExports, .editorAutomaticExportsInLine].contains(work) else { break }
            model.selectTool(.rectangle)
            model.pointerDown(at: Point(x: 5, y: 5))
            model.pointerDragged(to: Point(x: 30, y: 30))
            model.pointerUp(at: Point(x: 30, y: 30))
            await drain()
        case .maskSensitiveText:
            break
        case .pinCopy, .pinDrag, .reopenPin:
            let live = session
            _ = try? await pins.pin(live, currentSession: { live })
        case .keepClosedCapture:
            break
        }
        await drain()
        if work == .editorAutomaticExportsInLine { await printFromAnotherEditor() }
        gate.close()
    }

    /// Its export takes the slot that the work then waits for.
    private func printFromAnotherEditor() async {
        let other = EditorModel(session: session, environment: environment)
        editors.insert(other, at: 0)
        await waitFor("the other editor is drawn") { other.isPreviewReady && other.baseImage != nil }
        gate.close()
        otherExport = Task.immediate { _ = await other.export(.print) }
    }

    /// Starts the work, or `other` beside it, in this turn, as the app does.
    func start(_ other: Work? = nil) {
        running.append(
            Task.immediate {
                let told = await perform(other ?? work)
                finished += 1
                return told
            })
    }

    var isDone: Bool { finished == running.count }

    /// Waits for `condition`. False once nobody is there to go on.
    private func until(_ condition: () -> Bool) async -> Bool {
        while !condition() {
            if isInterrupted || Task.isCancelled { return false }
            await Task.yield()
        }
        return !isInterrupted
    }

    /// The person's steps and what they start. True when a failure was told.
    private func perform(_ work: Work) async -> Bool {
        switch work {
        case .captureRegion: return await captureRegion(delay: 0)
        case .captureAfterDelay: return await captureRegion(delay: 3)
        case .captureAskingPermission: return await captureRegion(delay: 0)
        case .captureWindow:
            capture.start(.window)
            guard
                await until({
                    if case .window = self.capture.selectionContext { true } else { self.capture.state != .selecting }
                }), case .window(let windows)? = capture.selectionContext, let window = windows.first
            else { return captureFailed }
            capture.commitSelection(.window(window))
            _ = await until { !self.capture.state.isActive }
            return captureFailed
        case .captureFrozenRegion:
            capture.start(.region)
            guard await until({ self.capture.state == .selecting && !self.gate.holds(["windows", "frames"]) }) else {
                return captureFailed
            }
            capture.toggleRegionFreeze(on: HeldServices.display)
            guard
                await until({
                    if case .preparing? = self.capture.regionFreeze { false } else { true }
                })
            else { return captureFailed }
            guard case .frozen? = capture.regionFreeze else {
                let told = captureFailed
                capture.cancel()
                return told
            }
            capture.commitSelection(Self.target)
            _ = await until { !self.capture.state.isActive }
            return captureFailed
        case .scrollManually, .scrollAutomatically:
            return await scrollToReview()
        case .acceptScroll:
            await scroll.accept()
            return scrollFailed
        case .presentCapture:
            let outcome = await quickActions.schedulePresentation(session, after: export.automaticExportPlan()).value
            return outcome.permissionDenied || outcome.exports.contains { Self.told($0) }
        case .pinCapture:
            let outcome = await quickActions.schedulePresentation(
                session, after: export.automaticExportPlan(), pinningIfAllowedBy: services
            ).value
            return outcome.permissionDenied || outcome.exports.contains { Self.told($0) }
                || quickActions.capture?.automaticPinFailure != nil
        case .thumbnailTimeout:
            _ = await until { self.quickActions.capture == nil }
            return false
        case .thumbnailPreview:
            do {
                try await quickActions.openPreview()
                return false
            } catch {
                return true
            }
        case .thumbnailCopy: return Self.told(await quickActions.copy())
        case .thumbnailCopyText:
            switch await quickActions.copyText().outcome {
            case .copied, .noText, .canceled, .rejectedBusy: return false
            default: return true
            }
        case .thumbnailDrag: return Self.told(await quickActions.drag())
        case .thumbnailSave:
            return Self.told(
                await quickActions.save(
                    choosing: { [gate] in
                        guard await gate.wait("chooseDestination") == .success else { return nil }
                        return (Self.folder.appending(path: "a.png"), .fixed(.png))
                    }, confirmReplacement: { _ in false }))
        case .thumbnailSaveOptimized: return Self.told(await quickActions.saveOptimized(using: dialogs))
        case .thumbnailPin: return await quickActions.pin() != nil
        case .maskSensitiveText:
            let model = EditorModel(session: session, environment: environment, autoRedacts: true)
            editors.append(model)
            return await model.autoRedactionSettled() == nil && model.notice == .maskingFailed
        case .editorAutomaticExports, .editorAutomaticExportsInLine:
            return await editor?.runAutomaticExports(export.automaticExportPlan()).contains { Self.told($0) } == true
        case .editorCopy: return await editorTold { await $0.export(.copy) }
        case .editorSave:
            return await editorTold {
                await $0.export(.save(Self.folder.appending(path: "a.png"), format: .fixed(.png), replacing: nil))
            }
        case .editorSaveToFolder: return await editorTold { await $0.export(.saveToPreferredFolder) }
        case .editorDrag: return await editorTold { await $0.export(.drag) }
        case .editorPrint: return await editorTold { await $0.export(.print) }
        case .editorCarousel: return await editorTold { await $0.exportCarouselSlices(count: 2, to: Self.folder) }
        case .editorPin:
            await editor?.pin()
            guard case .pinFailed? = editor?.notice else { return false }
            return true
        case .editorOutputPreview:
            editor?.setShowsOutputPreview(true)
            // Refused, with the reason, while a redaction looks for lines.
            guard editor?.showsOutputPreview == true else { return true }
            _ = await until { self.editor?.isOutputPreviewCurrent == true || self.editor?.isPreviewReady == false }
            return editor?.isPreviewReady == false
        case .recognizeText:
            await editor?.recognizeText()
            return editor?.recognition == .failed && editor?.notice == .recognitionFailed
        case .decodeQR:
            await editor?.decodeQR()
            return editor?.qr == .failed && editor?.notice == .recognitionFailed
        case .redactTextOnly:
            guard let editor else { return false }
            editor.selectTool(.redact)
            editor.setRedactsTextOnly(true)
            editor.pointerDown(at: Point(x: 40, y: 10))
            editor.pointerDragged(to: Point(x: 70, y: 40))
            editor.pointerUp(at: Point(x: 70, y: 40))
            _ = await until { editor.textRedaction == nil }
            return editor.notice == .textRedactionKeptArea
        case .snapHighlight:
            guard let editor else { return false }
            editor.selectTool(.highlighter)
            editor.setSnapsHighlighterToText(true)
            editor.pointerDown(at: Point(x: 40, y: 10))
            editor.pointerDragged(to: Point(x: 70, y: 20))
            editor.pointerUp(at: Point(x: 70, y: 20))
            _ = await until { !self.gate.holds(["textLineRegions"]) }
            return false
        case .addImageLayer:
            return await editor?.addImageLayer(from: .file(Self.folder.appending(path: "a.png"))) == false
                && editor?.notice != nil
        case .setBackgroundImage:
            return await editor?.setBackgroundImage(from: .file(Self.folder.appending(path: "a.png"))) == false
                && editor?.notice != nil
        case .pinCopy: return await pinTold(.copy)
        case .pinDrag: return await pinTold(.drag)
        case .reopenPin:
            guard let pin = pins.pins.first else { return false }
            do {
                guard try await pins.reopenSession(for: pin.id, assets: services) != nil else { return false }
            } catch {
                return true
            }
            effects.record("pin opened")
            return false
        case .keepClosedCapture:
            let model = EditorModel(session: session, environment: environment)
            closedCapture.close(model)
            _ = await until { self.closedCapture.isEmpty }
            return false
        case .importImage:
            guard case .failure = await importer.importImage(from: .file(Self.folder.appending(path: "a.png"))) else {
                return false
            }
            return true
        case .openFiles:
            return await !importer.openFiles(["a.png", "b.png"].map { Self.folder.appending(path: $0) }).isEmpty
        case .libraryCopy: return await copyToLibrary()
        case .libraryPDF:
            return await !library.exportPDF(library.items, in: libraryFolder, to: libraryExport)
                && library.lastError != nil
        case .libraryStitch:
            return await !library.stitchSelected(library.items, in: libraryFolder, to: libraryExport)
                && library.lastError != nil
        }
    }

    private let libraryFolder = FileManager.default.temporaryDirectory.appending(
        path: "recortia-work-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var libraryExport: URL { libraryFolder.appending(path: "export", directoryHint: .notDirectory) }

    /// Two real images in a folder of this run, listed as the Library window lists them.
    private func fillLibrary() async {
        do {
            try FileManager.default.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
            for name in ["a.png", "b.png"] {
                try await services.readFile(at: libraryFolder).write(to: libraryFolder.appending(path: name))
            }
        } catch {
            Issue.record("no Library folder: \(error)")
        }
        library.reload(root: libraryFolder)
        await waitFor("the Library lists its files") { library.items.count == 2 }
    }

    private var captureFailed: Bool {
        if case .failed = capture.state { return true }
        return capture.notice != nil
    }

    private var scrollFailed: Bool {
        if case .failed = scroll.state { return true }
        return scroll.notice != nil || scroll.partialReason != nil
    }

    private var dialogs: OptimizedSaveDialogs {
        OptimizedSaveDialogs(
            chooseDestination: { [gate] _ in
                await gate.wait("chooseDestination") == .success ? Self.folder.appending(path: "a.png") : nil
            }, confirmReplacement: { _ in false })
    }

    private static func told(_ outcome: ExportOutcome) -> Bool {
        switch outcome {
        case .failed, .rejectedBusy: true
        case .copied, .printed, .saved, .dragged, .uploaded, .alreadyCompleted, .canceled: false
        }
    }

    private func editorTold(_ export: (EditorModel) async -> ExportOutcome) async -> Bool {
        guard let editor else { return false }
        let outcome = await export(editor)
        return Self.told(outcome) && editor.notice != nil
    }

    private func pinTold(_ action: PinExportAction) async -> Bool {
        guard let pin = pins.pins.first else { return false }
        return Self.told(await pins.export(action, pin.id))
    }

    private func captureRegion(delay: Int) async -> Bool {
        capture.start(.region, delaySeconds: delay)
        guard
            await until({
                !self.capture.state.isActive
                    || (self.capture.state == .selecting && !self.gate.holds(["windows", "frames"]))
            }), capture.state == .selecting
        else { return captureFailed }
        capture.commitSelection(Self.target)
        _ = await until { !self.capture.state.isActive }
        return captureFailed
    }

    private func scrollToReview() async -> Bool {
        guard await scroll.begin() else { return scrollFailed }
        scroll.chooseTarget(Self.target)
        scroll.start()
        guard
            await until({
                [.collecting, .selecting, .armed].contains(self.scroll.state) == false
                    || (self.scroll.mode == .manual && self.scroll.acceptedFrames == 2)
            })
        else { return scrollFailed }
        scroll.stop()
        return scrollFailed
    }

    /// As the app does after a capture with the Library on: permission first, then the image, then the file.
    private func copyToLibrary() async -> Bool {
        let live = session
        let lease = export.beginLibraryCopy(of: live.document.id)
        defer { export.endLibraryCopy(lease) }
        guard
            await
                (try? export.makeSanitizedSnapshot(
                    for: live, options: export.exportOptions(for: .copy))) != nil
        else { return !lease.isRevoked }
        _ = lease.whileValid { effects.record("copied to the Library") }
        return false
    }

    // MARK: Events

    /// What happens to the app while the work waits.
    enum Event: String, CaseIterable, CustomTestStringConvertible {
        case screenLocked, sleeping, ownerClosed, documentChanged, settingTurnedOff, permissionLost, startedAgain

        var testDescription: String { rawValue }
    }

    /// False when the event was refused and changed nothing.
    func fire(_ event: Event) -> Bool {
        switch event {
        case .screenLocked, .sleeping:
            isInterrupted = true
            unattended.stop(because: event == .sleeping ? .sleeping : .screenLocked, editors: editors)
            // The app cancels the tasks it started itself (`AppModel.stopUnattendedWork`).
            if [
                .scrollManually, .scrollAutomatically, .presentCapture, .pinCapture, .editorAutomaticExports,
                .editorAutomaticExportsInLine,
            ].contains(work) {
                running.forEach { $0.cancel() }
            }
        case .ownerClosed:
            isInterrupted = true
            capture.cancel()
            scroll.cancel()
            quickActions.dismiss()
            pins.closeAll()
            editors.forEach { $0.close() }
            closedCapture.clear()
        case .documentChanged:
            guard let editor else { return false }
            let revision = editor.session.revision
            editor.selectAll()
            editor.nudgeSelection(dx: 3, dy: 0)
            // Output Preview has no selection.
            if editor.session.revision == revision { editor.setPadding(12) }
            return editor.session.revision != revision
        case .settingTurnedOff:
            settings.update {
                $0.autoCopy = false
                $0.autoSave = false
                $0.githubUpload = nil
                $0.automaticScrollingEnabled = false
                $0.snapsToInterfaceElements = false
                $0.keepsLocalLibrary = false
            }
        case .permissionLost:
            services.isGranted = false
            services.isTrusted = false
        case .startedAgain where work == .setBackgroundImage:
            // Only one image is read at a time, so the newer choice is a color.
            editor?.setBackground(.solid(.black))
        case .startedAgain:
            let finished = finished
            start()
            isInterrupted = true
            return self.finished == finished && capture.notice != .captureInProgress
        }
        return true
    }

    /// In which order the answers come.
    enum Order: CaseIterable {
        /// Every service answers before any time passes, and the shortest sleep ends first.
        case servicesFirst
        /// Any order, timeouts included.
        case random, anotherRandom
    }

    /// The call to answer next, or nil when the work is over.
    func nextCall(in order: Order, using random: inout SplitMix64) -> Gate.Call? {
        guard !isDone else { return nil }
        return switch order {
        case .servicesFirst: gate.waiting.min { ($0.duration ?? .zero, $0.id) < ($1.duration ?? .zero, $1.id) }
        case .random, .anotherRandom: gate.waiting.randomElement(using: &random)
        }
    }

    /// Answers `call` and lets everything run until it needs the next answer.
    func answer(_ call: Gate.Call, with answer: Gate.Answer = .success) async {
        gate.answer(call, with: answer)
        await settle()
    }

    /// All that the work did so far: what left the app, and what it added to the models.
    var results: [String] {
        var results = leaks + pins.pins.map { _ in "pinned" }
        if work.usesLibraryFolder, (try? libraryExport.checkResourceIsReachable()) == true {
            results.append("Library file written")
        }
        if scroll.state == .reviewing { results.append("scrolling capture in review") }
        if quickActions.expandedPreview != nil { results.append("preview opened") }
        if services.releasedImages > 0 { results.append("\(services.releasedImages) images let go") }
        if quickActions.capture == nil { results.append("no thumbnail") }
        for editor in editors {
            let document = editor.session.document
            results.append(
                "\(document.annotations.count) marks, \(document.masks.count) masks, \(document.layers.count) layers")
            if case .image = document.presentation.background { results.append("background image") }
            if case .recognized = editor.recognition { results.append("text read") }
            if case .decoded = editor.qr { results.append("code read") }
            if editor.isOutputPreviewCurrent { results.append("output shown") }
        }
        return results
    }

    /// Whether finished work told the person about a failure.
    var wasTold: Bool {
        get async {
            guard isDone else { return false }
            for task in running where await task.value { return true }
            return false
        }
    }

    /// Lets everything run until it needs an answer.
    func settle() async {
        await waitFor("the work to wait or to be over", limit: 100_000) { !gate.waiting.isEmpty || isDone }
        await drain(24)
    }
}
