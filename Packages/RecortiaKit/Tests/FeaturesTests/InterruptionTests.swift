import CoreGraphics
import Domain
import Foundation
import Testing

@testable import Features

/// Any task, whatever it returns.
protocol AnyTask: Sendable {
    var isCancelled: Bool { get }
    func finish() async
}

extension Task: AnyTask {
    func finish() async { _ = await result }
}

/// Interrupts every kind of work at every service call it waits for (PERM-02, SEC-07, FR-07).
///
/// One run starts the work, answers some of its calls, lets one event happen, and only then answers
/// the rest. After an event that ends the work nothing may leave the app, no task may still run, no
/// permission to write may stay, and the late answers may change nothing. `Work.outcome(of:)` says what
/// each event does to each kind of work; the compiler asks for a new kind or a new event.
///
/// The work is split over a few processes of its own. One run hands the main actor over thousands of
/// times, and next to every other test of this target each of those would wait for all of them.
@Suite("Every kind of work, interrupted at every wait", .timeLimit(.minutes(5)))
@MainActor
struct InterruptionTests {
    /// How many answers one run gives at most before the event.
    static let mostAnswers = 24

    @Test("An event ends the work it must end, at every wait", arguments: 0..<6)
    func interrupted(share: Int) async {
        await #expect(processExitsWith: .success) { [share] in
            for (index, work) in Work.allCases.enumerated() where index % 6 == share { await Self.interrupt(work) }
        }
    }

    private static func interrupt(_ work: Work) async {
        for event in World.Event.allCases {
            if case .doesNotMatter = work.outcome(of: event) { continue }
            var goesOn = false
            for order in World.Order.allCases {
                // Without an answer there is no order.
                var cut = order == .servicesFirst ? 0 : 1
                while cut <= mostAnswers, let problems = await run(work, event, order: order, cut: cut) {
                    switch work.outcome(of: event) {
                    case .stops, .writesNothing:
                        var found = problems.written
                        if case .stops = work.outcome(of: event) { found += problems.unfinished }
                        for problem in found {
                            Issue.record("\(work), \(event) after \(cut) answers (order \(order)): \(problem)")
                        }
                    case .goesOn:
                        goesOn = goesOn || !problems.written.isEmpty || !problems.unfinished.isEmpty
                    case .doesNotMatter:
                        break
                    }
                    cut += 1
                }
            }
            if case .goesOn(let why) = work.outcome(of: event) {
                #expect(goesOn, "\(work) no longer goes on after \(event) (\(why)): it stops now")
            }
        }
    }

    private struct Problems {
        /// What left the app, or still may.
        var written: [String] = []
        /// What still runs, or changed later.
        var unfinished: [String] = []
    }

    /// Nil once the work ends before `cut` answers.
    private static func run(_ work: Work, _ event: World.Event, order: World.Order, cut: Int) async -> Problems? {
        var random = SplitMix64(seed: order == .random ? 1 : 2)
        let world = World(work)
        await world.prepare()
        world.start()
        // Without an answer the event comes in the same turn as the start.
        if cut > 0 { await world.settle() }
        for _ in 1..<max(1, cut) {
            guard let call = world.nextCall(in: order, using: &random) else { break }
            await world.answer(call)
        }
        guard !world.isDone else {
            await world.tearDown()
            return nil
        }
        var problems = Problems()
        let before = world.leaks
        let pins = world.pins.pins.count
        let held = world.gate.waiting
        guard world.fire(event) else {
            await world.tearDown()
            return problems
        }
        if event.endsEverything {
            for lease in ObjectGraph(world).leases where !lease.value.isRevoked && !lease.value.isCommitted {
                problems.written.append("still has permission to write: \(lease.path)")
            }
        }
        await drain(24)
        if event.endsEverything {
            // An editor always draws its own window.
            for (path, task) in ObjectGraph(world).tasks where !task.isCancelled && !path.hasSuffix(".baseTask") {
                guard await !isFinished(task) else { continue }
                problems.unfinished.append("still runs: \(path)")
            }
        }
        // A file on its way to the disk or an upload already sent is finished, and the person is told.
        let isWriting = held.contains { ["save", "saveUnique", "uploadAnswer"].contains($0.name) }
        let after = PublicState(world)
        // Late answers. Work the event itself started, such as a new render, stays unanswered.
        // The editor draws its own window, whoever looks at it.
        for call in held {
            world.gate.answer(call, with: order == .anotherRandom && call.name != "renderBase" ? .failure : .success)
        }
        await drain(24)
        for _ in 0..<mostAnswers where event.isFollowedByAnswers {
            // After an edit the editor draws the new document, which changes what it shows.
            let calls = world.gate.waiting.filter { event != .documentChanged || !$0.name.hasPrefix("render") }
            guard let call = calls.first else { break }
            world.gate.answer(call)
            await drain(24)
        }
        let later = world.leaks.dropFirst(before.count)
        if !later.isEmpty { problems.written.append("then \(later.joined(separator: ", "))") }
        if event != .settingTurnedOff, world.pins.pins.count > pins { problems.written.append("then a pin appeared") }
        for change in PublicState(world).changes(from: after)
        where event.freezes(change.name, to: change.value)
            && !(isWriting
                && ["state", "notice", "noticeSerial", "session"].contains(change.name.split(separator: ".").last))
        {
            problems.unfinished.append("a late answer changed \(change.name): \(change.old) -> \(change.value)")
        }
        if event.isQuiet, !work.saysHowItEnds, !isWriting, await world.wasTold {
            problems.unfinished.append("then reported a failure")
        }
        await world.tearDown()
        return problems
    }

    private static func isFinished(_ task: any AnyTask) async -> Bool {
        var isFinished = false
        let watch = Task {
            await task.finish()
            isFinished = true
        }
        await drain(24)
        watch.cancel()
        return isFinished
    }
}

/// The tasks and write permissions that the models of a `World` hold, wherever they keep them.
@MainActor
struct ObjectGraph {
    private(set) var tasks: [(path: String, task: any AnyTask)] = []
    private(set) var leases: [(path: String, value: ExportLease)] = []
    private var seen: Set<ObjectIdentifier> = []

    init(_ world: World) {
        for (name, model) in world.models { visit(model, path: name) }
    }

    private mutating func visit(_ value: Any, path: String) {
        if let task = value as? any AnyTask { return tasks.append((path, task)) }
        if let lease = value as? ExportLease { return leases.append((path, lease)) }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .class:
            // Only Features' own objects hold work; images, documents and services do not.
            guard String(reflecting: mirror.subjectType).hasPrefix("Features."),
                seen.insert(ObjectIdentifier(value as AnyObject)).inserted
            else { return }
        case .struct:
            let name = String(reflecting: mirror.subjectType)
            guard name.hasPrefix("Features.") || name.hasPrefix("(") else { return }
        default: break
        }
        for (index, child) in mirror.children.enumerated() {
            visit(child.value, path: "\(path).\(child.label ?? "\(index)")")
        }
    }
}

/// What the views can see of the models, as text.
@MainActor
private struct PublicState {
    private var values: [String: Any] = [:]

    init(_ world: World) {
        for (name, model) in world.models {
            for child in Mirror(reflecting: model).children {
                guard let label = child.label.map({ $0.hasPrefix("_") ? String($0.dropFirst()) : $0 }),
                    Self.names.contains(label)
                else { continue }
                values["\(name).\(label)"] = child.value
            }
        }
    }

    func changes(from other: PublicState) -> [(name: String, old: String, value: String)] {
        values.sorted { $0.key < $1.key }.compactMap { name, value in
            let old = other.values[name]
            if let old, Self.isSame(old, value) { return nil }
            let texts = [old ?? "-", value].map { String(String(describing: $0).prefix(120)) }
            return (name, texts[0], texts[1])
        }
    }

    private static func isSame(_ a: Any, _ b: Any) -> Bool {
        func equals<Value: Equatable>(_ a: Value) -> Bool { a == b as? Value }
        if let a = a as? any Equatable { return equals(a) }
        return String(describing: a) == String(describing: b)
    }

    /// The names of all public variables of Features, read from its sources.
    private static let names: Set<String> = {
        let sources = (try? SwiftSource.files(in: "Packages/RecortiaKit/Sources/Features")) ?? [:]
        return Set(
            sources.values.flatMap {
                $0.matches(of: /\bpublic(?:\s+(?:private|internal)\(set\))?\s+var\s+(\w+)/).map { String($0.output.1) }
            })
    }()
}

extension World.Event {
    fileprivate var endsEverything: Bool { [.screenLocked, .sleeping, .ownerClosed].contains(self) }

    /// The person ended the work, so its end is no failure. A lock or a lost permission is told.
    fileprivate var isQuiet: Bool { [.sleeping, .ownerClosed, .settingTurnedOff].contains(self) }

    /// The work goes on without what the event forbids, so every later answer comes too.
    fileprivate var isFollowedByAnswers: Bool {
        endsEverything || [.settingTurnedOff, .permissionLost, .documentChanged].contains(self)
    }

    /// Whether a late answer may no longer set `name` to `value`.
    fileprivate func freezes(_ name: String, to value: String) -> Bool {
        switch self {
        case .screenLocked, .sleeping, .ownerClosed: !name.hasSuffix(".baseImage") && !name.hasSuffix(".renderSerial")
        // The newer export takes the slot that the earlier one frees.
        case .startedAgain: name != "export.state"
        // The rest of the capture goes on, and says what was left out.
        case .settingTurnedOff, .permissionLost: false
        // The editor says that the result was discarded.
        case .documentChanged:
            name.hasSuffix("Image") || name.hasSuffix("Preview") || value.hasPrefix("recognized")
                || value.hasPrefix("decoded")
        }
    }
}

extension World {
    fileprivate var models: [(String, Any)] {
        [
            ("capture", capture), ("scroll", scroll), ("quickActions", quickActions), ("export", export),
            ("pins", pins), ("importer", importer), ("closedCapture", closedCapture), ("library", library),
        ] + editors.enumerated().map { ("editor\($0.offset)", $0.element) }
    }
}

extension Work {
    /// What an event does to this work while it runs.
    enum Outcome {
        /// The work ends: nothing leaves the app, and nothing appears later.
        case stops
        /// Nothing leaves the app any more, but the work may still end on its own or say what happened.
        case writesNothing(String)
        /// The work goes on, and why that is right.
        case goesOn(String)
        /// This work has nothing to do with the event.
        case doesNotMatter
    }

    /// Work that tells the person how it ended when they, or sleep, end it.
    fileprivate var saysHowItEnds: Bool {
        switch self {
        // The whole area is covered instead of its text; the page can be scrolled by hand from here on.
        case .redactTextOnly, .scrollAutomatically: true
        // The thumbnail that would show the text is gone.
        case .thumbnailPin: true
        // No setting asks for the pin itself, so its own failure is still told.
        case .pinCapture: true
        default: false
        }
    }

    func outcome(of event: World.Event) -> Outcome {
        switch event {
        case .screenLocked, .sleeping: whenUnattended
        case .ownerClosed: whenClosed
        case .documentChanged: whenDocumentChanges
        case .settingTurnedOff: whenSettingIsTurnedOff
        case .permissionLost: whenPermissionIsLost
        case .startedAgain: whenStartedAgain
        }
    }

    /// The screen locks or the Mac sleeps. Work that nobody named here must stop.
    private var whenUnattended: Outcome {
        switch self {
        case .maskSensitiveText: .goesOn("it only hides more, and nothing leaves the editor before it ends")
        case .editorOutputPreview: .goesOn("it draws the editor's own window")
        case .addImageLayer, .setBackgroundImage, .importImage, .openFiles, .reopenPin:
            .goesOn("it opens in a window what the person already chose")
        case .acceptScroll: .goesOn("the person accepted the finished capture before")
        case .keepClosedCapture: .goesOn("the closed capture keeps its ten minutes")
        case .editorPin: .writesNothing("the editor says that the image was not pinned")
        case .captureRegion, .captureAfterDelay, .captureAskingPermission, .captureWindow, .captureFrozenRegion,
            .scrollManually, .scrollAutomatically, .presentCapture, .pinCapture, .thumbnailTimeout, .thumbnailPreview,
            .thumbnailCopy, .thumbnailCopyText, .thumbnailDrag, .thumbnailSave, .thumbnailSaveOptimized,
            .thumbnailPin, .editorAutomaticExports, .editorAutomaticExportsInLine, .editorCopy, .editorSave,
            .editorSaveToFolder, .editorDrag,
            .editorPrint, .editorCarousel, .recognizeText, .decodeQR, .redactTextOnly, .snapHighlight, .pinCopy,
            .pinDrag, .libraryCopy, .libraryPDF, .libraryStitch:
            .stops
        }
    }

    /// The person closes the window, thumbnail or pin that the work belongs to, or cancels the work.
    private var whenClosed: Outcome {
        switch self {
        case .libraryCopy, .libraryPDF, .libraryStitch, .importImage, .openFiles: .doesNotMatter
        case .editorPin: .writesNothing("the pin is refused once its editor is gone")
        case .pinCopy, .pinDrag: .writesNothing("the image of a closed pin is dropped once it is drawn")
        default: .stops
        }
    }

    /// The person edits the document. The image being exported or read is then an old one.
    private var whenDocumentChanges: Outcome {
        switch self {
        case .editorAutomaticExports, .editorAutomaticExportsInLine, .editorCopy, .editorSave, .editorSaveToFolder,
            .editorDrag, .editorPrint, .editorCarousel, .editorPin, .editorOutputPreview, .recognizeText, .decodeQR:
            .stops
        default: .doesNotMatter
        }
    }

    /// The person turns off the setting that started the work.
    private var whenSettingIsTurnedOff: Outcome {
        switch self {
        case .presentCapture, .pinCapture, .editorAutomaticExports, .editorAutomaticExportsInLine,
            .scrollAutomatically, .libraryCopy:
            .stops
        default: .doesNotMatter
        }
    }

    /// Screen Recording and Accessibility are taken back.
    private var whenPermissionIsLost: Outcome {
        switch self {
        case .captureRegion, .captureAfterDelay, .captureWindow, .captureFrozenRegion, .scrollAutomatically,
            .pinCapture:
            .stops
        default: .doesNotMatter
        }
    }

    /// The person starts the same work again. Unless that is refused, the earlier one no longer counts.
    private var whenStartedAgain: Outcome {
        switch self {
        case .captureRegion, .captureAfterDelay, .captureAskingPermission, .captureWindow, .captureFrozenRegion,
            .presentCapture, .pinCapture, .recognizeText, .decodeQR, .setBackgroundImage, .keepClosedCapture:
            .stops
        default: .doesNotMatter
        }
    }
}
