import Domain
import Foundation
import Testing

@testable import Features

/// A button or menu item is enabled by a `can…` property, and a shortcut runs the same command. In every
/// state of the app the two must agree: an enabled command does something, a disabled one changes nothing.
///
/// The states are every wait of every kind of work (`Work`), and in an editor also what the person may
/// be doing at that moment.
@Suite("A command is offered exactly when it does something", .timeLimit(.minutes(10)))
@MainActor
struct AvailabilityTests {
    /// Named after the property that offers it.
    enum Command: String, CaseIterable {
        case canUndo, canRedo, canEditObjects, canArrangeSelection, canTransformImage, canTransformLayers
        case canStartExport, canPin
        case canSaveStrokeColor, canSetTextAppearance, canSetArrowCurve
        case canAccept, canDiscard, canOpenPreview, canCopyText, canFreezeRegion
        /// Offers Cancel Export.
        case isExporting
    }

    /// Properties without a command here, and why.
    private static let others: [String: String] = [
        "canCheck": "UpdaterModel.check starts with it",
        "canGoBack": "it hides a button on two pages",
        "canKeepPreferences": "says only whether a saved color or framing would last",
        "canUndoTrash": "says only that there is something to bring back",
        "canStitchSelection": "says only how many files are selected",
    ]

    @Test("Every availability property belongs to a command here")
    func everyPropertyIsCovered() throws {
        let sources = try SwiftSource.files(in: "Packages/RecortiaKit/Sources/Features")
        let declared = Set(
            sources.values.flatMap { $0.matches(of: /public var (can[A-Z]\w*): Bool/).map { String($0.output.1) } })
        #expect(declared == Set(Command.allCases.map(\.rawValue)).subtracting(["isExporting"]).union(Self.others.keys))
    }

    @Test("Offered means it acts, refused means nothing changes")
    func offeredExactlyWhenItActs() async {
        await #expect(processExitsWith: .success) {
            var acted: Set<Command> = [], refused: Set<Command> = []
            for work in Work.allCases {
                for situation in Situation.allCases where situation == .none || work.isEditorState {
                    await Self.check(work, situation, acted: &acted, refused: &refused)
                }
            }
            // A command that was never offered, or never refused, was not tested.
            let all = Set(Command.allCases)
            #expect(acted == all, "never offered: \(all.subtracting(acted))")
            #expect(refused == all, "never refused: \(all.subtracting(refused))")
        }
    }

    /// What the person may be doing in the editor meanwhile.
    enum Situation: CaseIterable {
        case none, everythingSelected, layerSelected, typing, lookingAtOutput, dragging, undone, anotherExport, closed
        /// A slider or a color panel is open, and has changed something or nothing yet.
        case adjusting, aboutToAdjust
    }

    private static func check(
        _ work: Work, _ situation: Situation, acted: inout Set<Command>, refused: inout Set<Command>
    ) async {
        var tried: Set<Command> = []
        for cut in -1..<InterruptionTests.mostAnswers {
            guard let world = await world(work, situation, after: cut) else { return }
            let offered = Command.allCases.filter { world.offers($0) == true }
            for command in Command.allCases where world.offers(command) == false {
                refused.insert(command)
                guard !Self.alsoEndsSomethingElse(command, work, situation) else { continue }
                guard let change = await change(by: command, in: world) else { continue }
                guard await !happensByItself(change, work, situation, after: cut) else { continue }
                Issue.record(
                    """
                    \(work), \(situation), after \(cut) answers: \(command.rawValue) is false, but the command \
                    changed \(change.text)
                    """)
            }
            await world.tearDown()
            for command in offered where tried.insert(command).inserted {
                acted.insert(command)
                if await !acts(command, work, situation, after: cut),
                    await !acts(
                        command, work, situation, after: cut, isPatient: true)
                {
                    Issue.record(
                        """
                        \(work), \(situation), after \(cut) answers: \(command.rawValue) is true, but the command \
                        did nothing
                        """)
                }
            }
        }
    }

    /// Whether an offered command does something. On a busy Mac, what another thread sends can be late, so
    /// before "no" counts, a patient look waits for the offer and for the change.
    private static func acts(
        _ command: Command, _ work: Work, _ situation: Situation, after cut: Int, isPatient: Bool = false
    ) async -> Bool {
        guard let world = await world(work, situation, after: cut) else { return true }
        let looks = isPatient ? 400 : 0
        for _ in 0..<looks where world.offers(command) != true { await lookLater() }
        let acts = await change(by: command, in: world, looks: looks) != nil
        await world.tearDown()
        return acts
    }

    private static func lookLater() async {
        try? await Task.sleep(for: .milliseconds(5))
        await drain()
    }

    /// The two commands that give up what is going on when there is nothing of their own to do.
    private static func alsoEndsSomethingElse(_ command: Command, _ work: Work, _ situation: Situation) -> Bool {
        switch command {
        case .canUndo, .canRedo: situation == .dragging
        // `discard` is also Cancel for a capture that is not in review yet.
        case .canDiscard: [.scrollManually, .scrollAutomatically].contains(work)
        default: false
        }
    }

    /// What is different after a command, and how to see the same difference in another world.
    private struct Change {
        let text: String
        let isAlso: @MainActor (World) -> Bool
    }

    /// What the command does, or nil. A message alone is no change.
    private static func change(by command: Command, in world: World, looks: Int = 0) async -> Change? {
        let state = PublicState(world), effects = world.effects.all.count, calls = world.gate.names
        let isOffered = world.offers(command) == true
        await world.perform(command)
        if command == .isExporting, isOffered {
            // A canceled export ends once its render answers. It acted when nothing was delivered.
            await world.finishExport()
            let isCanceled = world.offers(.isExporting) == false && world.effects.all.count == effects
            return isCanceled ? Change(text: "the export", isAlso: { _ in false }) : nil
        }
        for _ in 0..<looks {
            if let change = difference(in: world, from: state, effects, calls) { return change }
            await lookLater()
        }
        return difference(in: world, from: state, effects, calls)
    }

    private static func difference(
        in world: World, from state: PublicState, _ effects: Int, _ calls: [String: Int]
    ) -> Change? {
        let changes = PublicState(world).changes(from: state).filter { !$0.name.lowercased().contains("notice") }
        if let change = changes.first {
            return Change(text: "\(change.name): \(change.old) -> \(change.value)") {
                PublicState($0).text(of: change.name) == change.value
            }
        }
        let sent = world.effects.all.count
        if sent != effects {
            return Change(text: "what left the app: \(world.effects.all)") { $0.effects.all.count >= sent }
        }
        let called = world.gate.names
        guard let new = called.first(where: { $0.value > calls[$0.key, default: 0] }) else { return nil }
        return Change(text: "the services: \(new.key) called") { $0.gate.names[new.key, default: 0] >= new.value }
    }

    /// Whether the same happens here without the command: on a busy Mac, work on another thread can end while
    /// a command is judged.
    private static func happensByItself(
        _ change: Change, _ work: Work, _ situation: Situation, after cut: Int
    ) async -> Bool {
        guard let world = await world(work, situation, after: cut) else { return false }
        for _ in 0..<400 where !change.isAlso(world) { await lookLater() }
        let isAlso = change.isAlso(world)
        await world.tearDown()
        return isAlso
    }

    /// Before the work starts for -1; nil once it is over before `cut` answers.
    private static func world(_ work: Work, _ situation: Situation, after cut: Int) async -> World? {
        var random = SplitMix64(seed: 1)
        let world = World(work)
        await world.prepare()
        if cut >= 0 {
            world.start()
            await world.settle()
        }
        for _ in 0..<max(0, cut) {
            guard let call = world.nextCall(in: .servicesFirst, using: &random) else {
                await world.tearDown()
                return nil
            }
            await world.answer(call)
        }
        await world.enter(situation)
        return world
    }
}

extension Work {
    /// The editor idle, exporting, masking a new capture and masking text; the rest look like these.
    fileprivate var isEditorState: Bool {
        [.decodeQR, .editorCopy, .maskSensitiveText, .redactTextOnly].contains(self)
    }
}

extension World {
    fileprivate func enter(_ situation: AvailabilityTests.Situation) async {
        guard let editor = editors.last else { return }
        switch situation {
        case .none: break
        case .everythingSelected:
            editor.selectTool(.select)
            editor.selectAll()
        case .layerSelected:
            editor.selectTool(.select)
            editor.setSelection(Set(editor.document.layers.map { .layer($0.id) }))
            editor.setStrokeColor(.yellow)
        case .typing:
            editor.selectAll()
            editor.selectTool(.text)
            editor.pointerDown(at: Point(x: 60, y: 50))
            editor.pointerUp(at: Point(x: 60, y: 50))
        case .lookingAtOutput:
            editor.selectAll()
            editor.setStrokeColor(.yellow)
            editor.setShowsOutputPreview(true)
        case .dragging:
            editor.selectTool(.rectangle)
            editor.pointerDown(at: Point(x: 5, y: 40))
            editor.pointerDragged(to: Point(x: 30, y: 55))
        case .undone: editor.undo()
        case .adjusting:
            editor.selectAll()
            editor.setStrokeColor(.yellow)
            editor.undo()
            editor.beginContinuousChange()
            editor.setStrokeColor(.white)
        case .aboutToAdjust: editor.beginContinuousChange()
        case .anotherExport:
            let other = EditorModel(session: EditorFixtures.session(width: 80, height: 60), environment: environment)
            Task.immediate { _ = await other.export(.print) }
        case .closed: editor.close()
        }
        await drain()
    }

    /// Answers what the editor's export still waits for.
    fileprivate func finishExport() async {
        while let editor = editors.last, editor.isExporting,
            let call = gate.waiting.first(where: { $0.duration == nil })
        {
            await answer(call)
        }
        await drain()
    }

    /// Whether the command's button would be enabled; nil when there is no such button.
    func offers(_ command: AvailabilityTests.Command) -> Bool? {
        let editor = editors.last
        return switch command {
        case .canUndo: editor?.canUndo
        case .canRedo: editor?.canRedo
        case .canEditObjects: editor?.canEditObjects
        case .canArrangeSelection: editor?.canArrangeSelection
        case .canTransformImage: editor?.canTransformImage
        case .canTransformLayers: editor?.canTransformLayers
        case .canStartExport: editor?.canStartExport
        case .canPin: editor?.canPin
        case .canSaveStrokeColor: editor?.canSaveStrokeColor
        case .canSetTextAppearance: editor?.canSetTextAppearance
        case .canSetArrowCurve: editor?.canSetArrowCurve
        case .canAccept: scroll.canAccept
        case .canDiscard: scroll.canDiscard
        case .canOpenPreview: quickActions.canOpenPreview
        case .canCopyText: quickActions.canCopyText
        case .canFreezeRegion: capture.canFreezeRegion
        case .isExporting: editor.map { $0.isExporting && !$0.isClosed }
        }
    }

    /// Runs the command as its shortcut does, whether or not it is offered.
    fileprivate func perform(_ command: AvailabilityTests.Command) async {
        let editor = editors.last
        switch command {
        case .canUndo: editor?.undo()
        case .canRedo: editor?.redo()
        case .canEditObjects:
            // Delete in the menu of an object. The click that opens the menu selects the object, offered or not.
            guard let editor, let layer = editor.document.layers.last?.id else { break }
            let selected = editor.selection
            editor.select(.layer(layer))
            editor.deleteSelection()
            if editor.document.layers.last?.id == layer { editor.selection = selected }
        case .canArrangeSelection: editor?.duplicateSelection()
        case .canTransformImage: editor?.transformImage(.rotateRight)
        case .canTransformLayers: editor?.transformSelectedLayers(.rotateRight)
        case .canStartExport: Task.immediate { _ = await editor?.export(.copy) }
        case .canPin: Task.immediate { await editor?.pin() }
        case .canSaveStrokeColor: editor?.saveCurrentStrokeColor()
        case .canSetTextAppearance: editor?.setTextBackgroundColor(.yellow)
        case .canSetArrowCurve: editor?.setArrowCurved(editor?.style.curvedArrows == false)
        case .canAccept: Task.immediate { await self.scroll.accept() }
        case .canDiscard: scroll.discard()
        case .canOpenPreview: Task.immediate { try? await self.quickActions.openPreview() }
        case .canCopyText: Task.immediate { _ = await self.quickActions.copyText() }
        case .canFreezeRegion: capture.toggleRegionFreeze(on: HeldServices.display)
        case .isExporting: editor?.cancelExport()
        }
        await drain()
    }
}
