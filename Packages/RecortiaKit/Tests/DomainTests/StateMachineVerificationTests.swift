import Foundation
import Testing

@testable import Domain

@Suite("Explicit Domain state machine verification")
struct StateMachineVerificationTests {

    // MARK: - 1. ImportSlotStateMachine

    @Test("ImportSlotStateMachine exhaustive state and event transition matrix")
    func importSlotTransitionMatrix() throws {
        let states: [ImportSlotState<Int>] = [
            .idle,
            .admitted(1),
            .admitted(2),
            .importing(1),
            .importing(2),
        ]
        let events: [ImportSlotEvent<Int>] = [
            .admit(id: 1, isCancelled: false),
            .admit(id: 1, isCancelled: true),
            .failAdmissionRead(id: 1),
            .failAdmissionRead(id: 2),
            .release(id: 1),
            .release(id: 2),
            .beginImport(id: 1),
            .beginImport(id: 2),
            .finishImport(id: 1, decodedAsset: false, isCancelled: false),
            .finishImport(id: 1, decodedAsset: true, isCancelled: false),
            .finishImport(id: 1, decodedAsset: true, isCancelled: true),
            .finishImport(id: 2, decodedAsset: true, isCancelled: true),
        ]

        for initial in states {
            for event in events {
                var machine = ImportSlotStateMachine(state: initial)
                switch (initial, event) {
                case (_, .admit(_, isCancelled: true)):
                    #expect(throws: ImportSlotRejection.cancelled) {
                        try machine.apply(event)
                    }
                    #expect(machine.state == initial)
                case (.idle, .admit(let id, isCancelled: false)):
                    let effect = try machine.apply(event)
                    #expect(effect == .none)
                    #expect(machine.state == .admitted(id))
                case (.admitted, .admit), (.importing, .admit):
                    #expect(throws: ImportSlotRejection.busy) {
                        try machine.apply(event)
                    }
                    #expect(machine.state == initial)
                case (.admitted(let current), .failAdmissionRead(let id)) where current == id:
                    #expect(try machine.apply(event) == .none)
                    #expect(machine.state == .idle)
                case (_, .failAdmissionRead):
                    #expect(try machine.apply(event) == .none)
                    #expect(machine.state == initial)
                case (.admitted(let current), .release(let id)) where current == id:
                    #expect(try machine.apply(event) == .none)
                    #expect(machine.state == .idle)
                case (_, .release):
                    #expect(try machine.apply(event) == .none)
                    #expect(machine.state == initial)
                case (.admitted(let current), .beginImport(let id)) where current == id:
                    #expect(try machine.apply(event) == .none)
                    #expect(machine.state == .importing(id))
                case (.idle, .beginImport):
                    #expect(throws: ImportSlotRejection.cancelled) {
                        try machine.apply(event)
                    }
                    #expect(machine.state == .idle)
                case (.admitted, .beginImport), (.importing, .beginImport):
                    #expect(throws: ImportSlotRejection.busy) {
                        try machine.apply(event)
                    }
                    #expect(machine.state == initial)
                case (.importing(let current), .finishImport(let id, let decodedAsset, let isCancelled))
                where current == id:
                    let effect = try machine.apply(event)
                    #expect(effect == (decodedAsset && isCancelled ? .releaseDecodedAsset : .none))
                    #expect(machine.state == .idle)
                case (_, .finishImport):
                    #expect(try machine.apply(event) == .none)
                    #expect(machine.state == initial)
                }
            }
        }
    }

    @Test("ImportSlotStateMachine bounded concurrent BFS preserves buffer ownership and asset release")
    func importSlotConcurrentBFS() {
        enum WorkerPhase: Hashable {
            case idle, admitted, decoding, done
        }
        struct World: Hashable {
            var slot = ImportSlotStateMachine<Int>()
            var nextID = 1
            var phases = [WorkerPhase.idle, .idle]
            var ids = [0, 0]
            var cancelled = [false, false]
            var delivered = [false, false]
            var releasedOnCancel = [false, false]
        }

        var visited: Set<World> = []
        var queue: [World] = [World()]
        visited.insert(queue[0])
        var head = 0

        while head < queue.count {
            let w = queue[head]
            head += 1

            let activeDecoders = w.phases.enumerated().filter { $0.element == .decoding }.map(\.offset)
            #expect(activeDecoders.count <= 1, "Multiple concurrent decoders owned buffers")
            if let owner = activeDecoders.first {
                #expect(w.slot.state == .importing(w.ids[owner]))
            }
            if w.slot.state == .idle {
                #expect(activeDecoders.isEmpty)
            }
            for i in 0..<2 where w.cancelled[i] && w.phases[i] == .done {
                #expect(!w.delivered[i], "Cancelled task delivered asset")
            }

            var nextStates: [World] = []
            for i in 0..<2 {
                if w.phases[i] == .idle, w.nextID <= 3 {
                    var admitOk = w
                    let newID = admitOk.nextID
                    if (try? admitOk.slot.apply(.admit(id: newID, isCancelled: admitOk.cancelled[i]))) != nil {
                        admitOk.nextID += 1
                        admitOk.phases[i] = .admitted
                        admitOk.ids[i] = newID
                        nextStates.append(admitOk)
                    } else {
                        var rejected = w
                        rejected.phases[i] = .done
                        nextStates.append(rejected)
                    }

                    var admitReadFail = w
                    let admitted =
                        (try? admitReadFail.slot.apply(.admit(id: newID, isCancelled: admitReadFail.cancelled[i])))
                        != nil
                    if admitted {
                        _ = try? admitReadFail.slot.apply(.failAdmissionRead(id: newID))
                        admitReadFail.nextID += 1
                        admitReadFail.phases[i] = .done
                        nextStates.append(admitReadFail)
                    }
                }
                if w.phases[i] == .admitted {
                    var begin = w
                    if (try? begin.slot.apply(.beginImport(id: begin.ids[i]))) != nil {
                        if begin.cancelled[i] {
                            _ = try? begin.slot.apply(
                                .finishImport(id: begin.ids[i], decodedAsset: false, isCancelled: true))
                            begin.phases[i] = .done
                        } else {
                            begin.phases[i] = .decoding
                        }
                    } else {
                        begin.phases[i] = .done
                    }
                    nextStates.append(begin)
                }
                if w.phases[i] == .decoding {
                    for decoded in [true, false] {
                        var finish = w
                        let effect =
                            (try? finish.slot.apply(
                                .finishImport(
                                    id: finish.ids[i], decodedAsset: decoded, isCancelled: finish.cancelled[i])))
                            ?? .none
                        if decoded {
                            if finish.cancelled[i] {
                                #expect(effect == .releaseDecodedAsset)
                                finish.releasedOnCancel[i] = true
                            } else {
                                #expect(effect == .none)
                                finish.delivered[i] = true
                            }
                        }
                        finish.phases[i] = .done
                        nextStates.append(finish)
                    }
                }
                if w.phases[i] != .done, !w.cancelled[i] {
                    var cancel = w
                    cancel.cancelled[i] = true
                    nextStates.append(cancel)
                }
            }
            for id in 1...3 {
                var rel = w
                _ = try? rel.slot.apply(.release(id: id))
                nextStates.append(rel)
            }

            for candidate in nextStates where visited.insert(candidate).inserted {
                queue.append(candidate)
            }
        }
        #expect(visited.count > 100)
    }

    // MARK: - 2. SettingsPrivacyStateMachine

    @Test("SettingsPrivacyStateMachine exhaustive load matrix and tamper/restart BFS")
    func settingsPrivacyMatrixAndBFS() {
        let blobs: [SettingsLoadBlob] = [
            .missing,
            .corrupted,
            .unsupportedSchema(Preferences.currentSchemaVersion + 1),
            .valid(grantsSideEffects: false, sealed: false, autoRedactsChoice: nil),
            .valid(grantsSideEffects: false, sealed: false, autoRedactsChoice: false),
            .valid(grantsSideEffects: false, sealed: false, autoRedactsChoice: true),
            .valid(grantsSideEffects: false, sealed: true, autoRedactsChoice: false),
            .valid(grantsSideEffects: false, sealed: true, autoRedactsChoice: true),
            .valid(grantsSideEffects: true, sealed: false, autoRedactsChoice: false),
            .valid(grantsSideEffects: true, sealed: true, autoRedactsChoice: false),
        ]

        for sealPresent in [false, true] {
            for blob in blobs {
                let machine = SettingsPrivacyStateMachine(blob: blob, sealPresent: sealPresent)
                switch blob {
                case .missing:
                    #expect(machine.loadIssue == (sealPresent ? .unverifiedConsent : nil))
                    #expect(machine.unverifiedPrivacyChoice == sealPresent)
                    #expect(machine.autoRedactsEffective == sealPresent)
                case .corrupted:
                    #expect(machine.loadIssue == .corrupted)
                    #expect(machine.unverifiedPrivacyChoice == sealPresent)
                    #expect(machine.autoRedactsEffective == sealPresent)
                case .unsupportedSchema(let version):
                    #expect(machine.loadIssue == .unsupportedSchema(version))
                    #expect(machine.unverifiedPrivacyChoice == sealPresent)
                    #expect(machine.autoRedactsEffective == sealPresent)
                    #expect(machine.persistDirective == .skipWrite)
                case .valid(let grantsSideEffects, let sealed, let choice):
                    let expectedUnverified = !sealed && (grantsSideEffects || sealPresent)
                    #expect(machine.loadIssue == (expectedUnverified ? .unverifiedConsent : nil))
                    #expect(machine.unverifiedPrivacyChoice == expectedUnverified)
                    #expect(machine.autoRedactsEffective == ((choice ?? false) || expectedUnverified))
                }
            }
        }

        // Bounded BFS across tamper, restart, routine edit, explicit review, and reset.
        enum DiskBlob: Hashable { case missing, corrupted, unsupportedSchema, valid }
        enum DiskSeal: Hashable { case none, valid, stale }
        struct World: Hashable {
            var diskBlob: DiskBlob = .missing
            var diskAutoRedact: Bool? = nil
            var diskGrantsSideEffects = false
            var diskSeal: DiskSeal = .none
            var keychainHasActiveSeal = false
            var loaded = false
            var machine = SettingsPrivacyStateMachine(blob: .missing, sealPresent: false)
            var sideEffects = false
            var ownerSealedMasking = false

            var sealPresent: Bool { diskSeal != .none || keychainHasActiveSeal }

            mutating func persist() {
                switch machine.persistDirective {
                case .skipWrite:
                    return
                case .write(let forcedAutoRedacts, let shouldSeal):
                    diskBlob = .valid
                    diskAutoRedact = forcedAutoRedacts ? true : machine.autoRedactsChoice
                    diskGrantsSideEffects = sideEffects
                    if shouldSeal {
                        diskSeal = .valid
                        keychainHasActiveSeal = true
                    } else {
                        diskSeal = .none
                    }
                }
            }
        }

        var visited: Set<World> = [World()]
        var queue: [World] = [World()]
        var head = 0

        while head < queue.count {
            let w = queue[head]
            head += 1

            if w.loaded && w.ownerSealedMasking {
                #expect(w.machine.autoRedactsEffective, "Sealed masking downgraded without explicit review/reset")
            }
            if w.loaded && w.machine.unverifiedPrivacyChoice {
                #expect(w.diskSeal != .valid, "Unverified privacy state produced a valid seal")
            }

            var next: [World] = []

            // Load / Restart
            var reloaded = w
            reloaded.loaded = true
            let blob: SettingsLoadBlob =
                switch w.diskBlob {
                case .missing: .missing
                case .corrupted: .corrupted
                case .unsupportedSchema: .unsupportedSchema(Preferences.currentSchemaVersion + 1)
                case .valid:
                    .valid(
                        grantsSideEffects: w.diskGrantsSideEffects,
                        sealed: w.diskSeal == .valid,
                        autoRedactsChoice: w.diskAutoRedact)
                }
            reloaded.machine = SettingsPrivacyStateMachine(blob: blob, sealPresent: w.sealPresent)
            reloaded.sideEffects =
                if case .valid = blob, reloaded.machine.loadIssue != .unverifiedConsent {
                    w.diskGrantsSideEffects
                } else {
                    false
                }
            next.append(reloaded)

            if w.loaded {
                // Routine edit (changes sideEffects only, never autoRedactsChoice).
                var routine = w
                routine.sideEffects.toggle()
                routine.machine.applyRoutineUpdate(autoRedactsChoice: routine.machine.autoRedactsChoice)
                routine.persist()
                next.append(routine)

                // Explicit enable.
                var enable = w
                if enable.machine.applyExplicitAutoRedactsReview(
                    true, preferencesChanged: enable.machine.autoRedactsChoice != true)
                {
                    enable.persist()
                    if enable.machine.persistDirective != .skipWrite {
                        enable.ownerSealedMasking = true
                    }
                    next.append(enable)
                }

                // Explicit disable (owner review).
                var disable = w
                if disable.machine.applyExplicitAutoRedactsReview(
                    false, preferencesChanged: disable.machine.autoRedactsChoice != false)
                {
                    disable.ownerSealedMasking = false
                    disable.persist()
                    next.append(disable)
                }

                // Reset to defaults.
                var reset = w
                reset.machine.applyResetToDefaults()
                reset.sideEffects = false
                reset.ownerSealedMasking = false
                reset.persist()
                next.append(reset)
            }

            // Attacker actions
            for autoVal in [Bool?.none, .some(false)] {
                for sideVal in [false, true] {
                    var tamper = w
                    tamper.diskBlob = .valid
                    tamper.diskAutoRedact = autoVal
                    tamper.diskGrantsSideEffects = sideVal
                    if tamper.diskSeal == .valid { tamper.diskSeal = .stale }
                    next.append(tamper)
                }
            }
            var corrupt = w
            corrupt.diskBlob = .corrupted
            if corrupt.diskSeal == .valid { corrupt.diskSeal = .stale }
            next.append(corrupt)

            var future = w
            future.diskBlob = .unsupportedSchema
            if future.diskSeal == .valid { future.diskSeal = .stale }
            next.append(future)

            var strip = w
            strip.diskSeal = .none
            next.append(strip)

            var delete = w
            delete.diskBlob = .missing
            delete.diskAutoRedact = nil
            delete.diskGrantsSideEffects = false
            if delete.diskSeal == .valid { delete.diskSeal = .stale }
            next.append(delete)

            for candidate in next where visited.insert(candidate).inserted {
                queue.append(candidate)
            }
        }
        #expect(visited.count > 500)
    }

    // MARK: - 3. ScrollSessionStateMachine

    @Test("ScrollSessionStateMachine enforces pauseEpoch fencing, autoStep gating, and Accept/Discard exclusion")
    func scrollSessionTransitionsAndInvariants() {
        var machine = ScrollSessionStateMachine<Int>()
        #expect(machine.phase == .idle)
        let began = machine.beginSession(id: 1)
        #expect(began)
        #expect(machine.phase == .selecting)
        let choseTarget = machine.chooseTarget(isAutomatic: true)
        #expect(choseTarget)
        #expect(machine.phase == .armed)
        let started = machine.startCollection()
        #expect(started)
        #expect(machine.phase == .collecting)

        // Cannot start auto-step when disabled or untrusted.
        #expect(!machine.canStartAutoStep(for: 1, automaticScrollingEnabled: false, accessibilityTrusted: true))
        #expect(!machine.canStartAutoStep(for: 1, automaticScrollingEnabled: true, accessibilityTrusted: false))

        let epoch0 = machine.beginAutoStep(for: 1, automaticScrollingEnabled: true, accessibilityTrusted: true)
        #expect(epoch0 == 0)
        // Second concurrent step refused while autoStepOwner == 1.
        let duplicateStep = machine.beginAutoStep(
            for: 1, automaticScrollingEnabled: true, accessibilityTrusted: true)
        #expect(duplicateStep == nil)

        // Pause -> Resume increments pauseEpoch twice; pre-pause step unwinding must reschedule, not fail.
        let paused = machine.pause()
        #expect(paused)
        #expect(machine.phase == .paused(.userPaused))
        let resumed = machine.resume()
        #expect(resumed)
        #expect(machine.phase == .collecting)
        #expect(machine.pauseEpoch == 2)
        let stepAfterPauseResume = machine.completeAutoStep(
            for: 1, startedEpoch: 0, automaticScrollingEnabled: true)
        #expect(stepAfterPauseResume == .rescheduleAfterPauseResume)
        #expect(machine.phase == .collecting)

        // Disabling automatic scrolling mid-step switches to manual cleanly.
        let epoch2 = machine.beginAutoStep(for: 1, automaticScrollingEnabled: true, accessibilityTrusted: true)
        #expect(epoch2 == 2)
        let stepAfterDisable = machine.completeAutoStep(
            for: 1, startedEpoch: 2, automaticScrollingEnabled: false)
        #expect(stepAfterDisable == .disableAutomatic)
        #expect(!machine.isAutomaticMode)

        // Stop while append in flight defers finish until append completes.
        machine.beginAppend()
        let deferred = machine.requestFinish(partial: nil, event: .stop)
        #expect(deferred == .deferred(stopStream: true))
        let pauseWhilePending = machine.pause()
        #expect(!pauseWhilePending, "Pause refused once pendingFinish is set")
        let resumeWhilePending = machine.resume()
        #expect(!resumeWhilePending, "Resume refused once pendingFinish is set")
        machine.finishAppend(for: 1)
        let pending = machine.consumePendingFinish()
        #expect(pending == ScrollPendingFinish(partial: nil, event: .stop))
        let finished = machine.completeFinish(event: .stop, acceptedFrameCount: 2)
        #expect(finished)
        #expect(machine.phase == .reviewing)
        #expect(machine.isPreparingPreview)

        // Cannot accept before preview ready.
        #expect(!machine.canAccept)
        let markedPreview = machine.markPreviewReady(for: 1)
        #expect(markedPreview)
        #expect(machine.canAccept && machine.canDiscard)

        // Accept excludes double Accept and Discard while assembling.
        let acceptID = machine.beginAccept()
        #expect(acceptID == 1)
        #expect(!machine.canAccept)
        #expect(!machine.canDiscard)
        let secondAccept = machine.beginAccept()
        #expect(secondAccept == nil)
        let discardedDuringAccept = machine.discard()
        #expect(!discardedDuringAccept.canceled)
        #expect(machine.phase == .reviewing)

        let accepted = machine.completeAccept(for: 1, succeeded: true)
        #expect(accepted)
        #expect(machine.phase == .accepted)
        #expect(machine.sessionID == nil)

        // Sleep cancels selecting/armed/collecting/paused, but preserves reviewing.
        let reset = machine.prepareBeginReset()
        #expect(reset)
        let began2 = machine.beginSession(id: 2)
        #expect(began2)
        let chose2 = machine.chooseTarget(isAutomatic: false)
        #expect(chose2)
        let started2 = machine.startCollection()
        #expect(started2)
        let sleepResult = machine.cancelForSleep()
        #expect(sleepResult == (canceled: true, stopStream: true))
        #expect(machine.phase == .canceled)

        // completeFinish returns false when the event cannot transition phase to .reviewing (e.g. paused + limitReached).
        var pausedMachine = ScrollSessionStateMachine<Int>()
        let pausedBegan = pausedMachine.beginSession(id: 3)
        let pausedChose = pausedMachine.chooseTarget(isAutomatic: false)
        let pausedStarted = pausedMachine.startCollection()
        let pausedState = pausedMachine.pause()
        let pausedLimitFinished = pausedMachine.completeFinish(event: .limitReached(.height), acceptedFrameCount: 1)
        #expect(pausedBegan && pausedChose && pausedStarted && pausedState)
        #expect(!pausedLimitFinished)
        #expect(pausedMachine.phase == .paused(.userPaused))
    }

    // MARK: - 4. CaptureMaskExportStateMachine & PinSlotStateMachine

    @Test("CaptureFollowUpRoute exhaustive routing matrix")
    func captureFollowUpMatrix() {
        for isEdit in [false, true] {
            for afterCapture in AfterCapture.allCases {
                for autoRedacts in [false, true] {
                    for forcesMasking in [false, true] {
                        let route = CaptureFollowUpRoute.decide(
                            isEditPurpose: isEdit,
                            afterCapture: afterCapture,
                            autoRedactsSensitiveText: autoRedacts,
                            forcesMasking: forcesMasking)
                        if !isEdit {
                            #expect(route == .recognizeText)
                        } else if forcesMasking || autoRedacts {
                            #expect(route == .editor(masksSensitiveText: true))
                        } else {
                            switch afterCapture {
                            case .openEditor: #expect(route == .editor(masksSensitiveText: false))
                            case .showQuickActions: #expect(route == .quickActions)
                            case .pin: #expect(route == .pin)
                            }
                        }
                    }
                }
            }
        }
    }

    @Test("PinSlotStateMachine enforces limits, budgets, generation fencing, and reopen TOCTOU")
    func pinSlotStateMachineInvariants() throws {
        var pins = PinSlotStateMachine<Int, Int>(maxPins: 2, maxTotalPixels: 1_000)

        // Reservations count against maxPins.
        let gen0 = pins.beginRenderReservation()
        #expect(gen0 == 0)
        try pins.insert(
            id: 10, sourceDocumentID: 1, privacyEpoch: 1, exportID: 100, pixelWidth: 20, pixelHeight: 20,
            hasUploadedURL: true)
        #expect(pins.holdsUploadedLink(for: 1))
        let overLimitGen = pins.beginRenderReservation()
        #expect(overLimitGen == nil, "1 open + 1 pending == maxPins(2)")
        pins.endRenderReservation()

        // Pixel budget enforcement & overflow protection.
        #expect(throws: PinSlotError.memoryBudgetExceeded) {
            try pins.insert(
                id: 11, sourceDocumentID: 1, privacyEpoch: 1, exportID: 101, pixelWidth: 30, pixelHeight: 30,
                hasUploadedURL: false)
        }
        #expect(throws: PinSlotError.memoryBudgetExceeded) {
            try pins.insert(
                id: 12, sourceDocumentID: 1, privacyEpoch: 1, exportID: 102, pixelWidth: Int.max, pixelHeight: 2,
                hasUploadedURL: false)
        }
        // Negative-times-negative and zero dimensions, plus retainedPixelCount + pixels integer overflow.
        for (w, h) in [(-10, -10), (0, 10), (10, 0), (Int.max, 1)] {
            #expect(throws: PinSlotError.memoryBudgetExceeded) {
                try pins.insert(
                    id: 13, sourceDocumentID: 1, privacyEpoch: 1, exportID: 103, pixelWidth: w, pixelHeight: h,
                    hasUploadedURL: false)
            }
        }

        // Reopen ticket rejected if privacy epoch invalidates pin mid-flight.
        let ticket1 = try #require(pins.beginReopen(for: 10))
        #expect(pins.acceptsReopen(ticket1))
        let invalidatedExports = pins.invalidate(documentID: 1, epoch: 2)
        #expect(invalidatedExports == [100])
        #expect(!pins.acceptsReopen(ticket1))
        #expect(!pins.holdsUploadedLink(for: 1))

        // Reopen ticket rejected if closeAll bumps requestGeneration.
        try pins.insert(
            id: 20, sourceDocumentID: 2, privacyEpoch: 1, exportID: 200, pixelWidth: 10, pixelHeight: 10,
            hasUploadedURL: true)
        let ticket2 = try #require(pins.beginReopen(for: 20))
        let closedExports = pins.closeAll()
        #expect(closedExports == [200])
        #expect(pins.requestGeneration == 1)
        #expect(!pins.acceptsReopen(ticket2))

        // Click-through requires keepsOnTop and unlockAll clears it.
        try pins.insert(
            id: 30, sourceDocumentID: 3, privacyEpoch: 1, exportID: 300, pixelWidth: 10, pixelHeight: 10,
            hasUploadedURL: false)
        pins.setClickThrough(true, for: 30)
        #expect(!pins.hasClickThroughPin)
        pins.setKeepsOnTop(true, for: 30)
        pins.setClickThrough(true, for: 30)
        #expect(pins.hasClickThroughPin)
        pins.setKeepsOnTop(false, for: 30)
        #expect(!pins.hasClickThroughPin)
        pins.setKeepsOnTop(true, for: 30)
        pins.setClickThrough(true, for: 30)
        pins.unlockAll()
        #expect(!pins.hasClickThroughPin)
    }

    @Test("CaptureMaskExportStateMachine enforces fail-closed masking, frozen batch baseline, and receipt routing")
    func captureMaskExportLifecycle() {
        let docID = DocumentID()
        let initial = RequestIdentity(documentID: docID, revision: 0, privacyEpoch: 0)
        let masked = RequestIdentity(documentID: docID, revision: 1, privacyEpoch: 1)
        let postUndo = RequestIdentity(documentID: docID, revision: 2, privacyEpoch: 2)

        // Masking pending blocks manual export; masking success freezes baseline; post-undo rejects batch.
        var sm = CaptureMaskExportStateMachine()
        sm.startCapture(
            isEditPurpose: true, afterCapture: .pin, autoRedactsSensitiveText: true, forcesMasking: false,
            hasAutomaticBatch: true, initialIdentity: initial)
        #expect(sm.route == .editor(masksSensitiveText: true))
        #expect(!sm.admitsManualExport())
        let batchWhilePending = sm.executeAutomaticBatch(liveIdentity: initial)
        #expect(!batchWhilePending)

        var undoCase = sm
        undoCase.settleMasking(succeeded: true, settledIdentity: masked)
        #expect(undoCase.admitsManualExport())
        // Masking notice holds the editor notice slot, so confirmed upload receipt routes to appAlert.
        #expect(undoCase.routeConfirmedUploadReceipt() == .appAlert)
        undoCase.dismissMaskingNotice()
        #expect(undoCase.routeConfirmedUploadReceipt() == .editorNotice)
        // Undo after masking makes batch stale relative to frozen baseline.
        let batchAfterUndo = undoCase.executeAutomaticBatch(liveIdentity: postUndo)
        #expect(!batchAfterUndo)
        #expect(undoCase.batch == .skipped)

        // Fresh baseline commits batch.
        var freshCase = sm
        freshCase.settleMasking(succeeded: true, settledIdentity: masked)
        let batchFresh = freshCase.executeAutomaticBatch(liveIdentity: masked)
        #expect(batchFresh)
        #expect(freshCase.batch == .completed)

        // Masking failure skips batch fail-closed.
        var failedCase = sm
        failedCase.settleMasking(succeeded: false, settledIdentity: masked)
        #expect(failedCase.masking == .failed)
        let batchFailed = failedCase.executeAutomaticBatch(liveIdentity: initial)
        #expect(!batchFailed)
        #expect(failedCase.batch == .skipped)
        #expect(!failedCase.masking.keepsClosedCapture)

        // Upload receipt never silently dropped across QuickActions/Pin dismissal.
        var pinFlow = CaptureMaskExportStateMachine()
        pinFlow.startCapture(
            isEditPurpose: true, afterCapture: .pin, autoRedactsSensitiveText: false, forcesMasking: false,
            hasAutomaticBatch: true, initialIdentity: initial)
        let batchPin = pinFlow.executeAutomaticBatch(liveIdentity: initial)
        #expect(batchPin)
        pinFlow.setSurfaceLinkOwnership(quickActions: false, pin: true)
        #expect(pinFlow.routeConfirmedUploadReceipt() == .pinWindow)
        pinFlow.setSurfaceLinkOwnership(quickActions: false, pin: false)
        #expect(pinFlow.routeConfirmedUploadReceipt() == .appAlert)
    }
}
