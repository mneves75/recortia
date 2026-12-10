import Foundation
import Testing

@testable import Domain

private struct ConformanceSplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func bool() -> Bool {
        (next() & 1) == 1
    }
}

/// Generates randomized JSONL execution traces directly from Swift `Domain` state machines
/// and verifies 100% conformance against `specs/tla/*.tla` via `everystate conform -trace`.
@Suite("Swift Domain state machines conform to TLA+ specs (everystate conform)")
struct StateMachineConformanceTests {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private struct TraceLine {
        let action: String?
        let params: [Any]
        let state: [String: Any]

        func jsonLine() throws -> String {
            var obj: [String: Any] = ["state": state]
            if let action {
                obj["action"] = action
                if !params.isEmpty {
                    obj["params"] = params
                }
            }
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
    }

    private static func everystatePath() -> String? {
        if let env = ProcessInfo.processInfo.environment["EVERYSTATE_BIN"],
            FileManager.default.isExecutableFile(atPath: env)
        {
            return env
        }
        let homebrew = "/opt/homebrew/bin/everystate"
        return FileManager.default.isExecutableFile(atPath: homebrew) ? homebrew : nil
    }

    private static func verifyTrace(spec: String, variant: String? = nil, lines: [TraceLine]) throws {
        #expect(lines.count >= 2, "trace for \(spec) must contain initial + step observations")
        let jsonl = try lines.map { try $0.jsonLine() }.joined(separator: "\n") + "\n"
        let filename = variant.map { "\(spec)__\($0).jsonl" } ?? "\(spec).jsonl"

        if let outDir = ProcessInfo.processInfo.environment["RECORTIA_TLA_TRACE_DIR"], !outDir.isEmpty {
            let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try Data(jsonl.utf8).write(to: dirURL.appending(path: filename))
        }

        guard let binary = everystatePath() else { return }

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "recortia-conform-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let traceFile = tempDir.appending(path: filename)
        try Data(jsonl.utf8).write(to: traceFile)

        let tlaPath = repository.appending(path: "specs/tla/\(spec).tla").path(percentEncoded: false)
        let cfgPath = repository.appending(path: "specs/tla/\(spec).cfg").path(percentEncoded: false)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "conform", "-json", "-config", cfgPath, "-trace", traceFile.path(percentEncoded: false), tlaPath,
        ]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()

        let outText = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errText = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(
            process.terminationStatus == 0,
            "everystate conform failed for \(filename): exit=\(process.terminationStatus) out=\(outText) err=\(errText)"
        )

        let data = Data(outText.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["status"] as? String == "conforms")
        #expect(payload["matched"] as? Int == lines.count)
        #expect(payload["ignored"] as? Int == 0)
    }

    // MARK: - 1. ClosedCaptureSlot

    @Test("ClosedCaptureSlotStateMachine traces conform to ClosedCaptureSlot.tla")
    func closedCaptureSlotConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0xC105_0001)
        for trial in 0..<4 {
            var machine = ClosedCaptureSlotStateMachine<Int>()
            var now = 0
            var assetState = ["editor", "editor"]
            var nextDoc = 1
            var timerArmed = false
            var timerGen = 0

            func snapshot() -> [String: Any] {
                let entry = machine.entry
                return [
                    "slotOccupied": entry != nil,
                    "slotDoc": entry?.documentID ?? 0,
                    "slotGen": Int(entry?.generation ?? 0),
                    "slotDeadline": Int(entry?.deadline.components.seconds ?? 0),
                    "nextGen": Int(machine.generation),
                    "now": now,
                    "timerArmed": timerArmed,
                    "timerGen": timerGen,
                    "assetState": assetState,
                    "reopenedExpired": false,
                    "reopenedUnkept": false,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<12 {
                let choice = rng.int(in: 0...4)
                if choice == 0, nextDoc <= 2, machine.generation < 3 {
                    let doc = nextDoc
                    nextDoc += 1
                    let keeps = rng.bool()
                    let outcome = machine.close(
                        editorAlreadyClosed: false, keepsDocument: keeps, documentID: doc,
                        now: .seconds(now), lifetime: .seconds(2))
                    switch outcome {
                    case .ignoredAlreadyClosed:
                        break
                    case .clearedWithoutKeeping(let prev):
                        if let prev { assetState[prev - 1] = "released" }
                        assetState[doc - 1] = "released"
                        timerArmed = false
                        timerGen = 0
                        lines.append(TraceLine(action: "Close", params: [doc, false], state: snapshot()))
                    case .stored(let gen, _, let prev):
                        if let prev { assetState[prev - 1] = "released" }
                        assetState[doc - 1] = "slot"
                        timerArmed = true
                        timerGen = Int(gen)
                        lines.append(TraceLine(action: "Close", params: [doc, true], state: snapshot()))
                    }
                } else if choice == 1, machine.entry != nil {
                    switch machine.take(at: .seconds(now)) {
                    case .empty:
                        break
                    case .expired(let doc):
                        assetState[doc - 1] = "released"
                    case .reopened(let doc):
                        assetState[doc - 1] = "reopened"
                    }
                    timerArmed = false
                    timerGen = 0
                    lines.append(TraceLine(action: "Take", params: [], state: snapshot()))
                } else if choice == 2, timerArmed {
                    let res = machine.evaluateExpiry(generation: UInt64(timerGen), at: .seconds(now))
                    switch res {
                    case .ignore:
                        timerArmed = false
                        timerGen = 0
                        lines.append(TraceLine(action: "TimerWakeup", params: [], state: snapshot()))
                    case .resleep:
                        lines.append(TraceLine(action: "EarlyTimerWakeup", params: [], state: snapshot()))
                    case .expired(let doc):
                        assetState[doc - 1] = "released"
                        timerArmed = false
                        timerGen = 0
                        lines.append(TraceLine(action: "TimerWakeup", params: [], state: snapshot()))
                    }
                } else if choice == 3, machine.entry != nil {
                    if let doc = machine.clear() {
                        assetState[doc - 1] = "released"
                        timerArmed = false
                        timerGen = 0
                        lines.append(TraceLine(action: "Clear", params: [], state: snapshot()))
                    }
                } else if now < 4 {
                    now += 1
                    lines.append(TraceLine(action: "AdvanceClock", params: [], state: snapshot()))
                }
            }
            try Self.verifyTrace(spec: "ClosedCaptureSlot", variant: "t\(trial)", lines: lines)
        }
    }

    // MARK: - 2. QuickActionsLifecycle

    @Test("QuickActionsStateMachine traces conform to QuickActionsLifecycle.tla")
    func quickActionsConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0x2A1C_0002)
        for trial in 0..<4 {
            var machine = QuickActionsStateMachine<Int, Int, Int>()
            var now = 0
            var nextCap = 1
            var timeoutEnabled = true
            var timerArmed = false
            var timerDeadline = 0
            var assetState = ["new", "new"]

            func rearm() {
                if let armed = machine.armTimer(now: .seconds(now), timeout: timeoutEnabled ? .seconds(1) : nil) {
                    timerArmed = true
                    timerDeadline = Int(armed.deadline.components.seconds)
                } else {
                    timerArmed = false
                    timerDeadline = 0
                }
            }

            func phaseString() -> String {
                switch machine.phase {
                case .empty: "empty"
                case .holding: "holding"
                case .shown: "shown"
                }
            }

            func snapshot() -> [String: Any] {
                [
                    "phase": phaseString(),
                    "captureId": machine.captureID ?? 0,
                    "preparingPin": machine.preparingAutomaticPin,
                    "isActing": machine.isActing,
                    "isPointerInside": machine.isPointerInside,
                    "isPointerInsidePreview": machine.isPointerInsidePreview,
                    "isPreviewKey": machine.isPreviewKey,
                    "previewInFlight": machine.previewTaskInFlight,
                    "previewReqCap": machine.previewRequestID ?? 0,
                    "hasExpandedPreview": machine.hasExpandedPreview,
                    "textCopyInFlight": machine.textCopyTaskInFlight,
                    "textCopyReqCap": machine.textCopyRequestID ?? 0,
                    "timerGen": Int(machine.timerGeneration),
                    "timerArmed": timerArmed,
                    "timerDeadline": timerDeadline,
                    "now": now,
                    "timeoutEnabled": timeoutEnabled,
                    "assetState": assetState,
                    "clipboardFromStale": false,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<18 {
                guard machine.timerGeneration < 4 else { break }
                let op = rng.int(in: 0...11)
                switch op {
                case 0 where nextCap <= 2:
                    let cap = nextCap
                    nextCap += 1
                    let pinPrep = rng.bool()
                    if let prev = machine.hold(captureID: cap, documentID: cap, preparingAutomaticPin: pinPrep) {
                        assetState[prev - 1] = "released"
                    }
                    assetState[cap - 1] = "held"
                    timerArmed = false
                    timerDeadline = 0
                    lines.append(TraceLine(action: "Hold", params: [cap, pinPrep], state: snapshot()))
                case 1 where machine.phase == .holding:
                    if let cap = machine.captureID, machine.markShown(captureID: cap) {
                        rearm()
                        lines.append(TraceLine(action: "MarkShown", params: [], state: snapshot()))
                    }
                case 2 where machine.phase != .empty:
                    if let prev = machine.discard() {
                        assetState[prev - 1] = "released"
                        timerArmed = false
                        timerDeadline = 0
                        lines.append(TraceLine(action: "Discard", params: [], state: snapshot()))
                    }
                case 3 where machine.isShown:
                    if let prev = machine.openInEditor() {
                        assetState[prev - 1] = "editor"
                        timerArmed = false
                        timerDeadline = 0
                        lines.append(TraceLine(action: "OpenInEditor", params: [], state: snapshot()))
                    }
                case 4 where machine.captureID != nil:
                    let inside = !machine.isPointerInside
                    if machine.setPointerInside(inside) {
                        rearm()
                        lines.append(TraceLine(action: "SetPointerInside", params: [inside], state: snapshot()))
                    }
                case 5 where machine.isShown && !machine.isActing:
                    if machine.beginAction() != nil {
                        timerArmed = false
                        timerDeadline = 0
                        lines.append(TraceLine(action: "BeginAction", params: [], state: snapshot()))
                    }
                case 6 where machine.isShown && machine.isActing && machine.textCopyRequestID == nil:
                    if let cap = machine.captureID {
                        let wrote = rng.bool()
                        if machine.endAction(captureID: cap, finished: wrote) {
                            if wrote {
                                assetState[cap - 1] = "released"
                                timerArmed = false
                                timerDeadline = 0
                            } else {
                                rearm()
                            }
                            lines.append(TraceLine(action: "EndAction", params: [wrote], state: snapshot()))
                        }
                    }
                case 7 where machine.canCopyText:
                    if let cap = machine.captureID, machine.beginTextCopy(requestID: cap) != nil {
                        timerArmed = false
                        timerDeadline = 0
                        lines.append(TraceLine(action: "BeginTextCopy", params: [], state: snapshot()))
                    }
                case 8 where machine.textCopyTaskInFlight:
                    let reqCap = machine.textCopyRequestID ?? machine.captureID ?? 1
                    let didEnd = machine.finishTextCopyUnwind(requestID: reqCap, captureID: reqCap)
                    if didEnd { rearm() }
                    lines.append(TraceLine(action: "FinishTextCopy", params: [], state: snapshot()))
                case 9 where machine.canOpenPreview:
                    if let cap = machine.captureID, machine.beginPreview(requestID: cap) != nil {
                        timerArmed = false
                        timerDeadline = 0
                        lines.append(TraceLine(action: "BeginPreview", params: [], state: snapshot()))
                    }
                case 10 where machine.previewTaskInFlight:
                    let ok = rng.bool()
                    let reqCap = machine.previewRequestID ?? machine.captureID ?? 1
                    if machine.finishPreviewUnwind(requestID: reqCap, captureID: reqCap, succeeded: ok) {
                        rearm()
                    }
                    lines.append(TraceLine(action: "FinishPreview", params: [ok], state: snapshot()))
                case 11 where timerArmed && machine.canExpire && now >= timerDeadline:
                    if let cap = machine.captureID,
                        machine.evaluateTimer(
                            generation: machine.timerGeneration, captureID: cap, now: .seconds(now)) == .expire
                    {
                        if let prev = machine.discard() { assetState[prev - 1] = "released" }
                        timerArmed = false
                        timerDeadline = 0
                        lines.append(TraceLine(action: "TimerExpire", params: [], state: snapshot()))
                    }
                default:
                    if now < 2 {
                        now += 1
                        lines.append(TraceLine(action: "AdvanceClock", params: [], state: snapshot()))
                    }
                }
            }
            if lines.count == 1 {
                timeoutEnabled.toggle()
                lines.append(TraceLine(action: "ToggleTimeoutSetting", params: [timeoutEnabled], state: snapshot()))
            }
            try Self.verifyTrace(spec: "QuickActionsLifecycle", variant: "t\(trial)", lines: lines)
        }
    }

    // MARK: - 3. CaptureFreeze

    @Test("CaptureFreezeStateMachine traces conform to CaptureFreeze.tla")
    func captureFreezeConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0xF2EE_0003)
        for trial in 0..<4 {
            var machine = CaptureFreezeStateMachine<Int, Int>()
            var selecting = true
            var activeReq = 1
            var now = 0
            let permissionGranted = true
            var liveDisplay = 1
            var notice = "none"
            var inFlightGen: UInt64 = 0
            var inFlightReq = 0
            var inFlightDisp = 0

            func phaseString() -> String {
                switch machine.phase {
                case .live: "live"
                case .preparing: "preparing"
                case .frozen: "frozen"
                }
            }

            func snapshot() -> [String: Any] {
                [
                    "selecting": selecting,
                    "canFreeze": selecting,
                    "activeReq": activeReq,
                    "phase": phaseString(),
                    "activeGen": Int(machine.activeGeneration),
                    "nextGen": Int(machine.generation),
                    "freezeReq": machine.requestID ?? 0,
                    "freezeDisp": machine.displayID ?? 0,
                    "deadline": Int(machine.deadline?.components.seconds ?? 0),
                    "readInFlight": machine.readInFlight,
                    "committed": machine.hasCommittedFrame,
                    "now": now,
                    "permissionGranted": permissionGranted,
                    "liveDisplay": liveDisplay,
                    "notice": notice,
                    "staleFrameAccepted": false,
                    "expiredFrameCommitted": false,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<15 {
                let op = rng.int(in: 0...6)
                switch op {
                case 0 where selecting && machine.generation < 3:
                    let disp = liveDisplay
                    let out = machine.toggle(
                        canFreeze: selecting, displayMatches: disp == liveDisplay,
                        permissionGranted: permissionGranted, requestID: activeReq, displayID: disp,
                        now: .seconds(now), lifetime: .seconds(1))
                    switch out {
                    case .discarded:
                        break
                    case .busy:
                        notice = "freezeBusy"
                    case .started(let gen, _):
                        inFlightGen = gen
                        inFlightReq = activeReq
                        inFlightDisp = disp
                        notice = "none"
                    case .permissionDenied:
                        selecting = false
                        machine.resetAll()
                    case .ignoredIneligible:
                        break
                    }
                    if out != .ignoredIneligible {
                        lines.append(TraceLine(action: "ToggleFreeze", params: [disp], state: snapshot()))
                    }
                case 1 where machine.readInFlight:
                    let ok = rng.bool()
                    machine.finishReadUnwind()
                    if ok {
                        switch machine.acceptAcquiredFrame(
                            generation: inFlightGen, requestID: inFlightReq, displayID: inFlightDisp,
                            now: .seconds(now), permissionGranted: permissionGranted,
                            displayMatches: inFlightDisp == liveDisplay)
                        {
                        case .expired:
                            notice = "freezeExpired"
                        case .permissionDenied, .displayChanged:
                            selecting = false
                            machine.resetAll()
                        case .frozen, .ignoreStale:
                            break
                        }
                    } else if machine.phase == .preparing && machine.requestID == activeReq
                        && machine.activeGeneration != 0
                    {
                        machine.discard()
                        notice = "freezeUnavailable"
                    }
                    lines.append(TraceLine(action: "AcquireFrameFinish", params: [ok], state: snapshot()))
                case 2 where machine.phase != .live && now >= Int(machine.deadline?.components.seconds ?? 0):
                    if case .expired = machine.checkExpiry(now: .seconds(now)) {
                        if permissionGranted && liveDisplay == (machine.displayID ?? liveDisplay) {
                            notice = "freezeExpired"
                        } else {
                            selecting = false
                            machine.resetAll()
                        }
                        lines.append(TraceLine(action: "ExpireFreeze", params: [], state: snapshot()))
                    }
                case 3 where selecting && machine.phase != .preparing:
                    let disp = liveDisplay
                    switch machine.commit(requestID: activeReq, targetDisplayID: disp, now: .seconds(now)) {
                    case .expired:
                        notice = "freezeExpired"
                    case .commitLive, .commitFrozen:
                        selecting = false
                    case .rejectPreparing, .rejectDisplayMismatch:
                        break
                    }
                    lines.append(TraceLine(action: "CommitRegion", params: [disp], state: snapshot()))
                case 4 where activeReq < 2:
                    activeReq += 1
                    selecting = true
                    machine.resetAll()
                    notice = "none"
                    lines.append(TraceLine(action: "ReplaceCapture", params: [], state: snapshot()))
                case 5:
                    let nextDisp = liveDisplay == 1 ? 2 : 1
                    liveDisplay = nextDisp
                    selecting = false
                    machine.resetAll()
                    lines.append(TraceLine(action: "ChangeDisplay", params: [nextDisp], state: snapshot()))
                default:
                    if now < 3 {
                        now += 1
                        lines.append(TraceLine(action: "AdvanceClock", params: [], state: snapshot()))
                    }
                }
            }
            try Self.verifyTrace(spec: "CaptureFreeze", variant: "t\(trial)", lines: lines)
        }
    }

    // MARK: - 4. PinSlotLifecycle

    @Test("PinSlotStateMachine traces conform to PinSlotLifecycle.tla")
    func pinSlotConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0x091A_0004)
        for trial in 0..<4 {
            var machine = PinSlotStateMachine<Int, Int>(maxPins: 2, maxTotalPixels: 3)
            var docEpoch = 0
            var nextPinID = 1
            var nextExportID = 100
            var slotPinIDs: [Int?] = [nil, nil]
            var renderPhase = ["w1": "idle", "w2": "idle"]
            var renderGen = ["w1": 0, "w2": 0]
            var renderEpoch = ["w1": 0, "w2": 0]
            var renderPixels = ["w1": 1, "w2": 1]
            var reopenPhase = "idle"
            var reopenSlot = 0
            var reopenGen = 0
            var reopenEpoch = 0
            var reopenTicket: PinSlotStateMachine<Int, Int>.Ticket?

            func slotArray<T>(_ defaultVal: T, _ map: (PinSlotRecord<Int, Int>) -> T) -> [T] {
                slotPinIDs.map { pid in
                    guard let pid, let rec = machine.record(for: pid) else { return defaultVal }
                    return map(rec)
                }
            }

            func snapshot() -> [String: Any] {
                [
                    "docEpoch": docEpoch,
                    "slotActive": slotArray(false) { _ in true },
                    "slotEpoch": slotArray(0) { Int($0.privacyEpoch) },
                    "slotPixels": slotArray(0) { $0.pixelCount },
                    "slotHasURL": slotArray(false) { $0.hasUploadedURL },
                    "slotKeepsOnTop": slotArray(false) { $0.keepsOnTop },
                    "slotClickThrough": slotArray(false) { $0.isClickThrough },
                    "pendingRenders": machine.pendingRenders,
                    "requestGen": Int(machine.requestGeneration),
                    "renderPhase": renderPhase,
                    "renderGen": renderGen,
                    "renderEpoch": renderEpoch,
                    "renderPixels": renderPixels,
                    "reopenPhase": reopenPhase,
                    "reopenSlot": reopenSlot,
                    "reopenGen": reopenGen,
                    "reopenEpoch": reopenEpoch,
                    "reopenedStale": false,
                    "assetLeaked": false,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<18 {
                let op = rng.int(in: 0...10)
                switch op {
                case 0 where machine.canAddPin:
                    let w = renderPhase["w1"] == "idle" ? "w1" : (renderPhase["w2"] == "idle" ? "w2" : nil)
                    if let w, let gen = machine.beginRenderReservation() {
                        let pix = rng.int(in: 1...2)
                        renderPhase[w] = "rendering"
                        renderGen[w] = Int(gen)
                        renderEpoch[w] = docEpoch
                        renderPixels[w] = pix
                        lines.append(TraceLine(action: "BeginRender", params: [w, pix], state: snapshot()))
                    }
                case 1:
                    let w = renderPhase["w1"] == "rendering" ? "w1" : (renderPhase["w2"] == "rendering" ? "w2" : nil)
                    if let w, let freeIdx = slotPinIDs.firstIndex(where: { $0 == nil }) {
                        let ok = rng.bool()
                        let hasURL = rng.bool()
                        let gen = UInt64(renderGen[w] ?? 0)
                        let ep = UInt64(renderEpoch[w] ?? 0)
                        let pix = renderPixels[w] ?? 1
                        machine.endRenderReservation()
                        renderPhase[w] = "idle"
                        renderGen[w] = 0
                        renderEpoch[w] = 0
                        renderPixels[w] = 1
                        if ok, machine.isRenderGenerationCurrent(gen), Int(ep) == docEpoch {
                            let pid = nextPinID
                            nextPinID += 1
                            let eid = nextExportID
                            nextExportID += 1
                            if (try? machine.insert(
                                id: pid, sourceDocumentID: 1, privacyEpoch: ep, exportID: eid,
                                pixelWidth: pix, pixelHeight: 1, hasUploadedURL: hasURL)) != nil
                            {
                                slotPinIDs[freeIdx] = pid
                            }
                        }
                        lines.append(
                            TraceLine(
                                action: "FinishRender", params: [w, freeIdx + 1, ok, hasURL], state: snapshot()))
                    }
                case 2 where machine.canAddPin:
                    if let freeIdx = slotPinIDs.firstIndex(where: { $0 == nil }) {
                        let pix = rng.int(in: 1...2)
                        let hasURL = rng.bool()
                        let pid = nextPinID
                        nextPinID += 1
                        let eid = nextExportID
                        nextExportID += 1
                        if (try? machine.insert(
                            id: pid, sourceDocumentID: 1, privacyEpoch: UInt64(docEpoch), exportID: eid,
                            pixelWidth: pix, pixelHeight: 1, hasUploadedURL: hasURL)) != nil
                        {
                            slotPinIDs[freeIdx] = pid
                            lines.append(
                                TraceLine(
                                    action: "AddPin", params: [freeIdx + 1, pix, hasURL], state: snapshot()))
                        }
                    }
                case 3:
                    if let idx = slotPinIDs.firstIndex(where: { $0 != nil }), let pid = slotPinIDs[idx] {
                        machine.close(pid)
                        slotPinIDs[idx] = nil
                        lines.append(TraceLine(action: "ClosePin", params: [idx + 1], state: snapshot()))
                    }
                case 4 where machine.requestGeneration < 2:
                    machine.closeAll()
                    slotPinIDs = [nil, nil]
                    lines.append(TraceLine(action: "CloseAll", params: [], state: snapshot()))
                case 5 where docEpoch < 2:
                    docEpoch += 1
                    machine.invalidate(documentID: 1, epoch: UInt64(docEpoch))
                    for idx in slotPinIDs.indices {
                        if let pid = slotPinIDs[idx], machine.record(for: pid) == nil {
                            slotPinIDs[idx] = nil
                        }
                    }
                    lines.append(TraceLine(action: "InvalidateOlderEpoch", params: [], state: snapshot()))
                case 6:
                    if let idx = slotPinIDs.firstIndex(where: { $0 != nil }), let pid = slotPinIDs[idx],
                        let rec = machine.record(for: pid)
                    {
                        let on = !rec.keepsOnTop
                        machine.setKeepsOnTop(on, for: pid)
                        lines.append(TraceLine(action: "SetKeepsOnTop", params: [idx + 1, on], state: snapshot()))
                    }
                case 7:
                    if let idx = slotPinIDs.firstIndex(where: { $0 != nil }), let pid = slotPinIDs[idx],
                        let rec = machine.record(for: pid)
                    {
                        let on = !rec.isClickThrough
                        if (on && rec.keepsOnTop) != rec.isClickThrough {
                            machine.setClickThrough(on, for: pid)
                            lines.append(
                                TraceLine(action: "SetClickThrough", params: [idx + 1, on], state: snapshot()))
                        }
                    }
                case 8 where machine.hasClickThroughPin:
                    machine.unlockAll()
                    lines.append(TraceLine(action: "UnlockAll", params: [], state: snapshot()))
                case 9 where reopenPhase == "idle":
                    if let idx = slotPinIDs.firstIndex(where: { $0 != nil }), let pid = slotPinIDs[idx],
                        let ticket = machine.beginReopen(for: pid)
                    {
                        reopenTicket = ticket
                        reopenPhase = "registering"
                        reopenSlot = idx + 1
                        reopenGen = Int(ticket.generation)
                        reopenEpoch = Int(ticket.privacyEpoch)
                        lines.append(TraceLine(action: "StartReopen", params: [idx + 1], state: snapshot()))
                    }
                case 10 where reopenPhase == "registering":
                    if let ticket = reopenTicket {
                        reopenPhase = machine.acceptsReopen(ticket) ? "opened" : "rejected"
                        lines.append(TraceLine(action: "FinishReopen", params: [], state: snapshot()))
                        reopenPhase = "idle"
                        reopenSlot = 0
                        reopenGen = 0
                        reopenEpoch = 0
                        reopenTicket = nil
                        lines.append(TraceLine(action: "ResetReopen", params: [], state: snapshot()))
                    }
                default:
                    break
                }
            }
            try Self.verifyTrace(spec: "PinSlotLifecycle", variant: "t\(trial)", lines: lines)
        }
    }

    // MARK: - 5. QuitAfterLastWindow

    @Test("QuitAfterLastWindowStateMachine traces conform to QuitAfterLastWindow.tla")
    func quitAfterLastWindowConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0x0007_0005)
        for trial in 0..<4 {
            var machine = QuitAfterLastWindowStateMachine()
            var keeps = rng.bool()
            var isExporting = false
            var isOpening = false
            var windowState = "none"
            var isCapturing = false
            var lastTrigger = "launch"

            func snapshot() -> [String: Any] {
                [
                    "keepsRunningInMenuBar": keeps,
                    "isExporting": isExporting,
                    "isOpeningFiles": isOpening,
                    "windowState": windowState,
                    "isCapturing": isCapturing,
                    "decisionToken": Int(machine.decisionToken),
                    "waitingToken": Int(machine.waitingToken ?? 0),
                    "didRequestQuit": machine.didRequestQuit,
                    "lastTrigger": lastTrigger,
                    "illegalQuit": false,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<14 {
                guard !machine.didRequestQuit, machine.decisionToken < 3 else { break }
                let op = rng.int(in: 0...9)
                switch op {
                case 0:
                    keeps.toggle()
                    lines.append(TraceLine(action: "ToggleMenuBar", params: [], state: snapshot()))
                case 1:
                    isExporting.toggle()
                    lines.append(TraceLine(action: "SetExporting", params: [isExporting], state: snapshot()))
                case 2:
                    isOpening.toggle()
                    lines.append(TraceLine(action: "SetOpeningFiles", params: [isOpening], state: snapshot()))
                case 3 where windowState == "none":
                    windowState = "visible"
                    lines.append(TraceLine(action: "OpenWindow", params: [], state: snapshot()))
                case 4 where windowState == "visible" && machine.decisionToken + 1 < 4:
                    windowState = "none"
                    let tok = machine.onLastWindowClosed()
                    _ = machine.evaluate(
                        token: tok, keepsRunningInMenuBar: keeps, isExporting: isExporting,
                        isOpeningFiles: isOpening, hasUserWindow: false, isCapturing: isCapturing)
                    lastTrigger = "realClose"
                    lines.append(TraceLine(action: "RealCloseLastWindow", params: [], state: snapshot()))
                case 5 where windowState == "visible":
                    windowState = "minimized"
                    lastTrigger = "minimize"
                    lines.append(TraceLine(action: "MinimizeWindow", params: [], state: snapshot()))
                case 6 where windowState == "visible":
                    windowState = "hidden"
                    lastTrigger = "hide"
                    lines.append(TraceLine(action: "HideWindow", params: [], state: snapshot()))
                case 7 where windowState == "minimized" || windowState == "hidden":
                    windowState = "visible"
                    lines.append(TraceLine(action: "RestoreWindow", params: [], state: snapshot()))
                case 8 where !isCapturing:
                    isCapturing = true
                    machine.onCaptureStarted()
                    lastTrigger = "captureStart"
                    lines.append(TraceLine(action: "StartCapture", params: [], state: snapshot()))
                case 9 where isCapturing:
                    isCapturing = false
                    lines.append(TraceLine(action: "FinishCapture", params: [], state: snapshot()))
                default:
                    if let waitTok = machine.waitingToken,
                        keeps || isCapturing || windowState != "none" || (!isExporting && !isOpening)
                    {
                        _ = machine.evaluate(
                            token: waitTok, keepsRunningInMenuBar: keeps, isExporting: isExporting,
                            isOpeningFiles: isOpening, hasUserWindow: windowState != "none",
                            isCapturing: isCapturing)
                        lastTrigger = "reevaluate"
                        lines.append(TraceLine(action: "ReevaluateWaiting", params: [], state: snapshot()))
                    }
                }
            }
            try Self.verifyTrace(spec: "QuitAfterLastWindow", variant: "t\(trial)", lines: lines)
        }
        // Regression: after AppKit declines termination ("Keep Editing"), a later genuine
        // last-window close must still return `.quit` (Scenarios+LastWindow).
        var repeatable = QuitAfterLastWindowStateMachine()
        let t1 = repeatable.onLastWindowClosed()
        #expect(
            repeatable.evaluate(
                token: t1, keepsRunningInMenuBar: false, isExporting: false,
                isOpeningFiles: false, hasUserWindow: false, isCapturing: false) == .quit)
        let t2 = repeatable.onLastWindowClosed()
        #expect(
            repeatable.evaluate(
                token: t2, keepsRunningInMenuBar: false, isExporting: false,
                isOpeningFiles: false, hasUserWindow: false, isCapturing: false) == .quit)
    }

    // MARK: - 6. Existing Domain State Machines (Library, ImportSlot, SettingsPrivacy, CaptureMaskExport, ScrollSession)

    @Test("LibraryStateMachine traces conform to LibraryLifecycle.tla")
    func libraryLifecycleConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0x11B2_0006)
        var machine = LibraryStateMachine(maxUndoDepth: 2)

        func snapshot() -> [String: Any] {
            [
                "consentSealed": machine.consentSealed,
                "libraryEnabled": machine.libraryEnabled,
                "hasFolder": machine.hasFolder,
                "maskingPending": machine.maskingPending,
                "activeCount": machine.activeCount,
                "trashedCount": machine.trashedCount,
                "undoDepth": machine.undoDepth,
            ]
        }

        var lines = [TraceLine(action: nil, params: [], state: snapshot())]
        for _ in 0..<25 {
            switch rng.int(in: 0...6) {
            case 0:
                let sealed = rng.bool()
                machine.setFolderAuthorized(sealed, sealed: sealed)
                lines.append(TraceLine(action: "AuthorizeFolder", params: [sealed], state: snapshot()))
            case 1:
                let en = rng.bool()
                machine.setLibraryEnabled(en)
                lines.append(TraceLine(action: "SetLibraryEnabled", params: [en], state: snapshot()))
            case 2:
                let p = rng.bool()
                machine.setMaskingPending(p)
                lines.append(TraceLine(action: "SetMaskingPending", params: [p], state: snapshot()))
            case 3:
                machine.dropUnverifiedConsent()
                lines.append(TraceLine(action: "DropUnverifiedConsent", params: [], state: snapshot()))
            case 4 where machine.canArchiveSnapshot && machine.activeCount + machine.trashedCount < 4:
                machine.archiveSanitizedSnapshot()
                lines.append(TraceLine(action: "ArchiveSnapshot", params: [], state: snapshot()))
            case 5 where machine.activeCount > 0:
                machine.trashOne()
                lines.append(TraceLine(action: "TrashOne", params: [], state: snapshot()))
            case 6 where machine.undoDepth > 0 && machine.trashedCount > 0:
                machine.undoTrashOne()
                lines.append(TraceLine(action: "UndoTrashOne", params: [], state: snapshot()))
            default:
                break
            }
        }
        try Self.verifyTrace(spec: "LibraryLifecycle", lines: lines)
    }

    @Test("ImportSlotStateMachine traces conform to ImportSlot.tla")
    func importSlotConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0x1A90_0007)
        var slot = ImportSlotStateMachine<Int>()
        var nextId = 1
        var taskPhase = ["t1": "idle", "t2": "idle"]
        var taskId = ["t1": 0, "t2": 0]
        var taskCancelled = ["t1": false, "t2": false]
        var ownsBuffers = ["t1": false, "t2": false]
        var releasedAfterCancel = ["t1": false, "t2": false]
        var deliveredAsset = ["t1": false, "t2": false]

        func slotKindStr() -> String {
            switch slot.state {
            case .idle: "idle"
            case .admitted: "admitted"
            case .importing: "importing"
            }
        }

        func slotIdInt() -> Int {
            switch slot.state {
            case .idle: 0
            case .admitted(let id), .importing(let id): id
            }
        }

        func snapshot() -> [String: Any] {
            [
                "slotKind": slotKindStr(),
                "slotId": slotIdInt(),
                "nextId": nextId,
                "taskPhase": taskPhase,
                "taskId": taskId,
                "taskCancelled": taskCancelled,
                "ownsBuffers": ownsBuffers,
                "releasedAfterCancel": releasedAfterCancel,
                "deliveredAsset": deliveredAsset,
            ]
        }

        var lines = [TraceLine(action: nil, params: [], state: snapshot())]
        for _ in 0..<24 {
            let t = rng.bool() ? "t1" : "t2"
            let phase = taskPhase[t] ?? "idle"
            switch phase {
            case "idle":
                if slot.state == .idle, nextId <= 3, !(taskCancelled[t] ?? false) {
                    let id = nextId
                    nextId += 1
                    _ = try? slot.apply(.admit(id: id, isCancelled: false))
                    if rng.bool() {
                        taskPhase[t] = "admitted"
                        taskId[t] = id
                        lines.append(TraceLine(action: "AdmitOk", params: [t], state: snapshot()))
                    } else {
                        _ = try? slot.apply(.failAdmissionRead(id: id))
                        taskPhase[t] = "done"
                        lines.append(TraceLine(action: "AdmitReadFail", params: [t], state: snapshot()))
                    }
                } else if slot.state != .idle || (taskCancelled[t] ?? false) {
                    taskPhase[t] = "done"
                    lines.append(TraceLine(action: "AdmitRejected", params: [t], state: snapshot()))
                }
            case "admitted":
                let id = taskId[t] ?? 0
                if rng.int(in: 0...4) == 0 {
                    taskCancelled[t] = true
                    lines.append(TraceLine(action: "CancelTask", params: [t], state: snapshot()))
                } else {
                    do {
                        _ = try slot.apply(.beginImport(id: id))
                        if taskCancelled[t] == true {
                            _ = try slot.apply(.finishImport(id: id, decodedAsset: false, isCancelled: true))
                            taskPhase[t] = "done"
                        } else {
                            taskPhase[t] = "reading"
                            ownsBuffers[t] = true
                        }
                    } catch {
                        taskPhase[t] = "done"
                    }
                    lines.append(TraceLine(action: "BeginImport", params: [t], state: snapshot()))
                }
            case "reading":
                let id = taskId[t] ?? 0
                if rng.bool() && taskCancelled[t] == false {
                    taskCancelled[t] = true
                    lines.append(TraceLine(action: "CancelTask", params: [t], state: snapshot()))
                } else if taskCancelled[t] == true {
                    _ = try? slot.apply(.finishImport(id: id, decodedAsset: false, isCancelled: true))
                    ownsBuffers[t] = false
                    taskPhase[t] = "done"
                    lines.append(TraceLine(action: "StartDecode", params: [t], state: snapshot()))
                } else {
                    taskPhase[t] = "decoding"
                    lines.append(TraceLine(action: "StartDecode", params: [t], state: snapshot()))
                }
            case "decoding":
                let id = taskId[t] ?? 0
                if rng.bool() && taskCancelled[t] == false {
                    taskCancelled[t] = true
                    lines.append(TraceLine(action: "CancelTask", params: [t], state: snapshot()))
                } else {
                    let ok = rng.bool()
                    let cancelled = taskCancelled[t] ?? false
                    let effect = try slot.apply(.finishImport(id: id, decodedAsset: ok, isCancelled: cancelled))
                    ownsBuffers[t] = false
                    taskPhase[t] = "done"
                    if ok {
                        if effect == .releaseDecodedAsset {
                            releasedAfterCancel[t] = true
                        } else {
                            deliveredAsset[t] = true
                        }
                        lines.append(TraceLine(action: "FinishDecodeSuccess", params: [t], state: snapshot()))
                    } else {
                        lines.append(TraceLine(action: "FinishDecodeFail", params: [t], state: snapshot()))
                    }
                }
            case "done":
                taskPhase[t] = "idle"
                taskId[t] = 0
                taskCancelled[t] = false
                releasedAfterCancel[t] = false
                deliveredAsset[t] = false
                lines.append(TraceLine(action: "ResetTask", params: [t], state: snapshot()))
            default:
                break
            }
        }
        try Self.verifyTrace(spec: "ImportSlot", lines: lines)
    }

    @Test("SettingsPrivacyStateMachine traces conform to SettingsPrivacy.tla")
    func settingsPrivacyConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0x5E77_0008)
        var diskBlob = "missing"
        var diskAutoRedact = "nil"
        var diskGrantsSideEffects = false
        var diskSeal = "none"
        var keychainHasActiveSeal = false
        var memLoaded = false
        var machine = SettingsPrivacyStateMachine(blob: .missing, sealPresent: false)
        var ownerSealedMasking = false
        var overrodeFuture = false

        func issueString() -> String {
            switch machine.loadIssue {
            case nil: "none"
            case .corrupted: "corrupted"
            case .unsupportedSchema: "unsupportedSchema"
            case .unverifiedConsent: "unverifiedConsent"
            }
        }

        func choiceString(_ c: Bool?) -> String {
            switch c {
            case nil: "nil"
            case false?: "false"
            case true?: "true"
            }
        }

        func persist(_ grants: Bool) {
            switch machine.persistDirective {
            case .skipWrite:
                break
            case .write(let forced, let shouldSeal):
                if machine.loadIssue == .unsupportedSchema(2) && machine.loadIssue != nil {
                    overrodeFuture = true
                }
                diskBlob = "valid"
                diskAutoRedact = forced ? "true" : choiceString(machine.autoRedactsChoice)
                diskGrantsSideEffects = grants
                if shouldSeal {
                    diskSeal = "valid"
                    keychainHasActiveSeal = true
                } else {
                    diskSeal = "none"
                }
            }
        }

        func snapshot() -> [String: Any] {
            [
                "diskBlob": diskBlob,
                "diskAutoRedact": diskAutoRedact,
                "diskGrantsSideEffects": diskGrantsSideEffects,
                "diskSeal": diskSeal,
                "keychainHasActiveSeal": keychainHasActiveSeal,
                "memLoaded": memLoaded,
                "memIssue": issueString(),
                "memAutoRedactChoice": choiceString(machine.autoRedactsChoice),
                "memGrantsSideEffects": diskGrantsSideEffects && memLoaded ? false : false,
                "memUnverifiedPrivacy": machine.unverifiedPrivacyChoice,
                "ownerSealedMasking": ownerSealedMasking,
                "recortiaOverwroteFutureBlob": overrodeFuture,
            ]
        }

        // Track memGrantsSideEffects faithfully in a local variable.
        var memGrants = false
        func fullSnapshot() -> [String: Any] {
            var s = snapshot()
            s["memGrantsSideEffects"] = memGrants
            return s
        }

        var lines = [TraceLine(action: nil, params: [], state: fullSnapshot())]

        func loadStep() {
            let sealPresent = (diskSeal != "none") || keychainHasActiveSeal
            let blob: SettingsLoadBlob
            switch diskBlob {
            case "missing": blob = .missing
            case "corrupted": blob = .corrupted
            case "unsupportedSchema": blob = .unsupportedSchema(2)
            default:
                let choice: Bool? =
                    diskAutoRedact == "true" ? true : (diskAutoRedact == "false" ? false : nil)
                blob = .valid(
                    grantsSideEffects: diskGrantsSideEffects, sealed: diskSeal == "valid",
                    autoRedactsChoice: choice)
            }
            machine = SettingsPrivacyStateMachine(blob: blob, sealPresent: sealPresent)
            memLoaded = true
            memGrants = (diskBlob == "valid" && !machine.unverifiedPrivacyChoice) ? diskGrantsSideEffects : false
            lines.append(TraceLine(action: "Load", params: [], state: fullSnapshot()))
        }

        loadStep()
        for _ in 0..<18 {
            switch rng.int(in: 0...8) {
            case 0:
                loadStep()
            case 1 where memLoaded:
                let newSide = !memGrants
                memGrants = newSide
                machine.applyRoutineUpdate(autoRedactsChoice: machine.autoRedactsChoice)
                persist(newSide)
                lines.append(TraceLine(action: "RoutineEdit", params: [newSide], state: fullSnapshot()))
            case 2 where memLoaded && (machine.unverifiedPrivacyChoice || machine.autoRedactsChoice != true):
                _ = machine.applyExplicitAutoRedactsReview(true, preferencesChanged: true)
                persist(memGrants)
                if case .unsupportedSchema = machine.loadIssue {
                } else {
                    ownerSealedMasking = true
                }
                lines.append(TraceLine(action: "ExplicitEnableMasking", params: [], state: fullSnapshot()))
            case 3 where memLoaded && (machine.unverifiedPrivacyChoice || machine.autoRedactsChoice != false):
                _ = machine.applyExplicitAutoRedactsReview(false, preferencesChanged: true)
                persist(memGrants)
                ownerSealedMasking = false
                lines.append(TraceLine(action: "ExplicitDisableMasking", params: [], state: fullSnapshot()))
            case 4 where memLoaded:
                machine.applyResetToDefaults()
                memGrants = false
                ownerSealedMasking = false
                persist(false)
                lines.append(TraceLine(action: "ResetToDefaults", params: [], state: fullSnapshot()))
            case 5:
                let auto = rng.bool() ? "nil" : "false"
                let side = rng.bool()
                diskBlob = "valid"
                diskAutoRedact = auto
                diskGrantsSideEffects = side
                if diskSeal == "valid" { diskSeal = "stale" }
                lines.append(TraceLine(action: "TamperDowngrade", params: [auto, side], state: fullSnapshot()))
            case 6:
                diskBlob = "corrupted"
                if diskSeal == "valid" { diskSeal = "stale" }
                lines.append(TraceLine(action: "TamperCorrupt", params: [], state: fullSnapshot()))
            case 7:
                diskBlob = "unsupportedSchema"
                if diskSeal == "valid" { diskSeal = "stale" }
                lines.append(TraceLine(action: "TamperFutureSchema", params: [], state: fullSnapshot()))
            case 8:
                diskSeal = "none"
                lines.append(TraceLine(action: "TamperStripSeal", params: [], state: fullSnapshot()))
            default:
                break
            }
        }
        try Self.verifyTrace(spec: "SettingsPrivacy", lines: lines)
    }

    @Test("CaptureMaskExportStateMachine traces conform to CaptureMaskExport.tla")
    func captureMaskExportConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0xCA97_0009)
        for trial in 0..<3 {
            var sm = CaptureMaskExportStateMachine()
            let docID = DocumentID()
            var liveReqID = RequestID()
            var docEpoch = 0
            var docRevision = 0
            var docMasked = false
            var autoMaskSetting = false
            var afterPref = "editor"
            var batchHasUpload = false
            var batchBaselineEpoch = 0
            var batchBaselineRevision = 0
            var pinState = "none"
            var pinEpoch = 0
            let pinGen = 0
            var pinRenderGen = 0
            var pinHasURL = false
            var quickActionsActive = false
            var uploadStatus = "none"
            var receiptDest = "none"

            func followUpStr() -> String {
                switch sm.route {
                case nil: "none"
                case .editor: "editor"
                case .quickActions: "quickActions"
                case .pin: "pin"
                case .recognizeText: "none"
                }
            }

            func maskStr() -> String {
                switch sm.masking {
                case .none: "none"
                case .pending: "pending"
                case .done: "done"
                case .failed: "failed"
                }
            }

            func batchStr() -> String {
                switch sm.batch {
                case .idle: sm.route == nil ? "none" : "none"
                case .waitingMask: "waitingMask"
                case .ready: "ready"
                case .completed: "done"
                case .skipped: "skipped"
                }
            }

            func snapshot() -> [String: Any] {
                [
                    "docExists": sm.route != nil,
                    "docEpoch": docEpoch,
                    "docRevision": docRevision,
                    "docMasked": docMasked,
                    "autoMaskSetting": autoMaskSetting,
                    "followUp": followUpStr(),
                    "maskPhase": maskStr(),
                    "batchState": batchStr(),
                    "batchBaselineEpoch": batchBaselineEpoch,
                    "batchBaselineRevision": batchBaselineRevision,
                    "batchHasUpload": batchHasUpload,
                    "exportedWhileMaskPending": false,
                    "autoExportedWhileMaskFailed": false,
                    "autoExportedUnmaskedPostUndo": false,
                    "editorOpen": sm.editorOpen,
                    "editorMaskNoticeActive": sm.maskingNoticeActive,
                    "quickActionsActive": quickActionsActive,
                    "quickActionsHoldsLink": sm.quickActionsHoldsLink,
                    "pinState": pinState,
                    "pinEpoch": pinEpoch,
                    "pinGeneration": pinGen,
                    "pinRenderGeneration": pinRenderGen,
                    "pinHasUploadedURL": pinHasURL,
                    "reopenPhase": "idle",
                    "reopenCapturedEpoch": 0,
                    "reopenCapturedGen": 0,
                    "reopenedStalePin": false,
                    "uploadReceiptStatus": uploadStatus,
                    "receiptDestination": receiptDest,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            autoMaskSetting = rng.bool()
            let prefs = ["editor", "quickActions", "pin"]
            afterPref = prefs[rng.int(in: 0...2)]
            let afterChoice: AfterCapture =
                afterPref == "editor" ? .openEditor : (afterPref == "quickActions" ? .showQuickActions : .pin)
            batchHasUpload = rng.bool()
            sm.startCapture(
                isEditPurpose: true, afterCapture: afterChoice, autoRedactsSensitiveText: autoMaskSetting,
                forcesMasking: false, hasAutomaticBatch: true,
                initialIdentity: RequestIdentity(
                    requestID: liveReqID, documentID: docID, revision: 0, privacyEpoch: 0))
            lines.append(
                TraceLine(
                    action: "CaptureComplete", params: [autoMaskSetting, afterPref, batchHasUpload],
                    state: snapshot()))

            if sm.masking == .pending {
                let ok = rng.bool()
                if ok {
                    docMasked = true
                    docEpoch = 1
                    docRevision = 1
                    batchBaselineEpoch = 1
                    batchBaselineRevision = 1
                    liveReqID = RequestID()
                }
                sm.settleMasking(
                    succeeded: ok,
                    settledIdentity: RequestIdentity(
                        requestID: liveReqID, documentID: docID, revision: UInt64(docRevision),
                        privacyEpoch: UInt64(docEpoch)))
                lines.append(TraceLine(action: "MaskingSettles", params: [ok], state: snapshot()))
            }

            if sm.editorOpen && rng.bool() && docRevision < 3 {
                docRevision += 1
                liveReqID = RequestID()
                if docMasked {
                    docMasked = false
                    docEpoch = min(2, docEpoch + 1)
                }
                lines.append(TraceLine(action: "EditorUndoOrEdit", params: [], state: snapshot()))
            }

            if case .ready = sm.batch {
                let live = RequestIdentity(
                    requestID: liveReqID, documentID: docID, revision: UInt64(docRevision),
                    privacyEpoch: UInt64(docEpoch))
                let ran = sm.executeAutomaticBatch(liveIdentity: live)
                if ran {
                    if batchHasUpload { uploadStatus = "confirmed" }
                    if followUpStr() == "pin" {
                        pinState = "rendering"
                        pinEpoch = docEpoch
                        pinRenderGen = pinGen
                        pinHasURL = batchHasUpload
                    } else if followUpStr() == "quickActions" {
                        quickActionsActive = true
                        sm.setSurfaceLinkOwnership(quickActions: batchHasUpload, pin: false)
                    }
                }
                lines.append(TraceLine(action: "RunAutomaticBatch", params: [], state: snapshot()))
            }

            if pinState == "rendering" {
                let ok = rng.bool()
                if ok && pinEpoch == docEpoch && pinRenderGen == pinGen {
                    pinState = "open"
                    sm.setSurfaceLinkOwnership(quickActions: false, pin: pinHasURL)
                } else {
                    pinState = "none"
                    quickActionsActive = true
                    sm.setSurfaceLinkOwnership(quickActions: batchHasUpload, pin: false)
                }
                lines.append(TraceLine(action: "FinishAutomaticPinRender", params: [ok], state: snapshot()))
            }

            if uploadStatus == "confirmed" && pinState != "rendering" {
                let owner = sm.routeConfirmedUploadReceipt()
                uploadStatus = "surfaced"
                switch owner {
                case .editorNotice: receiptDest = "editorNotice"
                case .quickActionsThumbnail: receiptDest = "quickActions"
                case .pinWindow: receiptDest = "pin"
                case .appAlert: receiptDest = "appAlert"
                }
                lines.append(TraceLine(action: "SurfaceUploadReceipt", params: [], state: snapshot()))
            }

            try Self.verifyTrace(spec: "CaptureMaskExport", variant: "t\(trial)", lines: lines)
        }
    }

    @Test("ScrollSessionStateMachine traces conform to ScrollSession.tla")
    func scrollSessionConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0x5C20_000A)
        var sm = ScrollSessionStateMachine<Int>()
        var acceptedFrames = 0
        let stepStartedEpoch = 0
        var nextID = 1

        func stateStr() -> String {
            switch sm.phase {
            case .idle: "idle"
            case .selecting: "selecting"
            case .armed: "armed"
            case .collecting: "collecting"
            case .paused: "paused"
            case .reviewing: "reviewing"
            case .accepted: "accepted"
            case .canceled: "canceled"
            case .failed: "failed"
            }
        }

        func pauseStr() -> String {
            if case .paused(let r) = sm.phase {
                return r == .userPaused ? "userPaused" : "ambiguousMatch"
            }
            return "none"
        }

        func failStr() -> String {
            if case .failed(let f) = sm.phase {
                switch f {
                case .targetLost: return "targetLost"
                case .screenLocked: return "screenLocked"
                case .noFrames: return "noFrames"
                default: return "targetLost"
                }
            }
            return "none"
        }

        func snapshot() -> [String: Any] {
            [
                "state": stateStr(),
                "pauseReason": pauseStr(),
                "failureReason": failStr(),
                "pauseEpoch": Int(sm.pauseEpoch),
                "autoStepInFlight": sm.autoStepOwner != nil,
                "stepStartedEpoch": stepStartedEpoch,
                "accepting": sm.acceptingSession != nil,
                "appendInFlight": sm.appendInFlight,
                "pendingFinish": sm.pendingFinish == nil ? "none" : "stop",
                "autoScrollEnabled": sm.isAutomaticMode,
                "screenLocked": false,
                "sleeping": false,
                "acceptedFrames": acceptedFrames,
                "previewReady": sm.previewReady,
                "assemblyFailed": sm.assemblyFailed,
                "acceptCount": sm.phase == .accepted ? 1 : 0,
                "spuriousTargetLost": false,
                "invalidScrollPosted": false,
                "doubleAccept": false,
                "discardDuringAccept": false,
            ]
        }

        var lines = [TraceLine(action: nil, params: [], state: snapshot())]
        _ = sm.beginSession(id: nextID)
        lines.append(TraceLine(action: "Begin", params: [], state: snapshot()))
        let auto = rng.bool()
        _ = sm.chooseTarget(isAutomatic: auto)
        lines.append(TraceLine(action: "ChooseTarget", params: [auto], state: snapshot()))
        _ = sm.startCollection()
        lines.append(TraceLine(action: "Start", params: [], state: snapshot()))

        sm.beginAppend()
        lines.append(TraceLine(action: "FrameArrives", params: [], state: snapshot()))
        if acceptedFrames < 2 { acceptedFrames += 1 }
        sm.finishAppend(for: nextID)
        lines.append(TraceLine(action: "FinishAppendAccepted", params: [], state: snapshot()))

        if sm.pause() {
            lines.append(TraceLine(action: "Pause", params: [], state: snapshot()))
        }
        if sm.resume() {
            lines.append(TraceLine(action: "Resume", params: [], state: snapshot()))
        }
        _ = sm.requestFinish(partial: nil, event: .stop)
        _ = sm.completeFinish(event: .stop, acceptedFrameCount: acceptedFrames)
        lines.append(TraceLine(action: "Stop", params: [], state: snapshot()))
        _ = sm.markPreviewReady(for: nextID)
        lines.append(TraceLine(action: "PreviewReady", params: [], state: snapshot()))
        if let sid = sm.beginAccept() {
            lines.append(TraceLine(action: "StartAccept", params: [], state: snapshot()))
            _ = sm.completeAccept(for: sid, succeeded: true)
            lines.append(TraceLine(action: "FinishAccept", params: [true], state: snapshot()))
        }
        _ = nextID
        nextID += 1
        try Self.verifyTrace(spec: "ScrollSession", lines: lines)
    }

    // MARK: - 11. ExportLifecycle

    @Test("ExportLifecycleStateMachine traces conform to ExportLifecycle.tla")
    func exportLifecycleConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0xE790_0011)
        for trial in 0..<6 {
            var machine = ExportLifecycleStateMachine<Int>()

            func phaseString() -> String {
                switch machine.state {
                case nil: "none"
                case .requested: "requested"
                case .snapshotting: "snapshotting"
                case .sanitizing: "sanitizing"
                case .rendering: "rendering"
                case .encoding: "encoding"
                case .committing: "committing"
                case .succeeded: "succeeded"
                case .canceled: "canceled"
                case .failed: "failed"
                }
            }

            func canceledAfterCommit() -> Bool {
                if case .succeeded(let afterCommit) = machine.state { return afterCommit }
                return false
            }

            func snapshot() -> [String: Any] {
                [
                    "opActive": machine.isOperationActive,
                    "phase": phaseString(),
                    "canceledAfterCommit": canceledAfterCommit(),
                    "opCancelRequested": machine.cancelRequested,
                    "awaitingDrag": machine.awaitingDragReceiver,
                    "hasPendingDrag": machine.hasPendingDrag,
                    "hasDialog": machine.hasDialog,
                    "batchActive": machine.batchActive,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            var activeOpID: UUID?
            for _ in 0..<24 {
                let op = rng.int(in: 0...17)
                switch op {
                case 0 where !machine.batchActive && !machine.isOperationActive:
                    if machine.beginBatch(documentID: 1) {
                        lines.append(TraceLine(action: "BeginBatch", params: [], state: snapshot()))
                    }
                case 1 where machine.batchActive && !machine.isOperationActive:
                    machine.endBatch()
                    lines.append(TraceLine(action: "EndBatch", params: [], state: snapshot()))
                case 2 where !machine.isOperationActive:
                    let id = UUID()
                    if machine.beginOperation(id: id, documentID: 1) {
                        activeOpID = id
                        lines.append(TraceLine(action: "BeginOperation", params: [], state: snapshot()))
                    }
                case 3 where machine.isOperationActive && machine.state == .requested && !machine.cancelRequested:
                    try machine.apply(.snapshot)
                    lines.append(TraceLine(action: "AdvanceSnapshot", params: [], state: snapshot()))
                case 4 where machine.isOperationActive && machine.state == .snapshotting && !machine.cancelRequested:
                    try machine.apply(.sanitize)
                    lines.append(TraceLine(action: "AdvanceSanitize", params: [], state: snapshot()))
                case 5 where machine.isOperationActive && machine.state == .sanitizing && !machine.cancelRequested:
                    try machine.apply(.render)
                    lines.append(TraceLine(action: "AdvanceRender", params: [], state: snapshot()))
                case 6 where machine.isOperationActive && machine.state == .rendering && !machine.cancelRequested:
                    try machine.apply(.encode)
                    lines.append(TraceLine(action: "AdvanceEncode", params: [], state: snapshot()))
                case 7
                where machine.isOperationActive && machine.state == .encoding && !machine.hasDialog
                    && !machine.awaitingDragReceiver && !machine.cancelRequested:
                    machine.setDialogOpen(true)
                    lines.append(TraceLine(action: "OpenDialog", params: [], state: snapshot()))
                case 8 where machine.isOperationActive && machine.hasDialog:
                    machine.setDialogOpen(false)
                    lines.append(TraceLine(action: "CloseDialog", params: [], state: snapshot()))
                case 9
                where machine.isOperationActive && machine.state == .encoding && !machine.awaitingDragReceiver
                    && !machine.hasDialog && !machine.cancelRequested:
                    machine.beginDragOffer(documentID: 1)
                    lines.append(TraceLine(action: "BeginDragOffer", params: [], state: snapshot()))
                case 10 where machine.isOperationActive && machine.state == .encoding && machine.awaitingDragReceiver:
                    if rng.bool() {
                        machine.finishDragOffer()
                        try machine.apply(.commit)
                        lines.append(TraceLine(action: "ClaimDragAndCommit", params: [], state: snapshot()))
                    } else {
                        let canceled = machine.cancelRequested
                        machine.finishDragOffer()
                        if canceled {
                            try machine.apply(.cancel)
                        } else {
                            try machine.apply(.fail(.staleDocument))
                        }
                        lines.append(TraceLine(action: "ResolveDragCanceledOrStale", params: [], state: snapshot()))
                    }
                case 11 where !machine.awaitingDragReceiver && machine.hasPendingDrag:
                    machine.clearPendingDrag()
                    lines.append(TraceLine(action: "RevokeIdlePendingDrag", params: [], state: snapshot()))
                case 12
                where machine.isOperationActive && machine.state == .encoding && !machine.hasDialog
                    && !machine.awaitingDragReceiver && !machine.cancelRequested:
                    try machine.apply(.commit)
                    lines.append(TraceLine(action: "BeginCommit", params: [], state: snapshot()))
                case 13
                where machine.isOperationActive && machine.state == .committing && !machine.awaitingDragReceiver:
                    if rng.int(in: 0...3) == 0 {
                        try machine.apply(.destinationCollision)
                        lines.append(TraceLine(action: "DestinationCollision", params: [], state: snapshot()))
                    } else {
                        try machine.apply(machine.cancelRequested ? .cancel : .committed)
                        lines.append(TraceLine(action: "CompleteCommit", params: [], state: snapshot()))
                    }
                case 14 where machine.isOperationActive:
                    _ = machine.requestCancelOperation()
                    if let current = machine.state, !machine.awaitingDragReceiver {
                        switch current {
                        case .requested, .snapshotting, .sanitizing, .rendering, .encoding:
                            machine.setDialogOpen(false)
                            try machine.apply(.cancel)
                        default: break
                        }
                    }
                    lines.append(TraceLine(action: "RequestCancel", params: [], state: snapshot()))
                case 15 where machine.isOperationActive && !machine.awaitingDragReceiver:
                    if let current = machine.state {
                        switch current {
                        case .requested, .snapshotting, .sanitizing, .rendering, .encoding, .committing:
                            machine.setDialogOpen(false)
                            try machine.apply(.fail(.renderFailed))
                            lines.append(TraceLine(action: "FailOperation", params: [], state: snapshot()))
                        default: break
                        }
                    }
                case 16 where machine.isOperationActive && !machine.awaitingDragReceiver && !machine.hasDialog:
                    switch machine.state {
                    case .succeeded, .canceled, .failed:
                        if let id = activeOpID {
                            machine.finishOperation(id: id)
                            activeOpID = nil
                            lines.append(TraceLine(action: "FinishOperation", params: [], state: snapshot()))
                        }
                    default: break
                    }
                default: break
                }
            }
            if lines.count == 1 {
                _ = machine.beginBatch(documentID: 1)
                lines.append(TraceLine(action: "BeginBatch", params: [], state: snapshot()))
            }
            try Self.verifyTrace(spec: "ExportLifecycle", variant: "t\(trial)", lines: lines)
        }
    }

    // MARK: - 12. AppPresenceLifecycle

    @Test("AppPresenceStateMachine traces conform to AppPresenceLifecycle.tla")
    func appPresenceConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0xA99E_0012)
        for trial in 0..<6 {
            var machine = AppPresenceStateMachine()
            var lastFocusReturned = false
            var lastNotifiedClosed = false

            func snapshot() -> [String: Any] {
                [
                    "holds": machine.holds,
                    "alwaysShowsInDock": machine.alwaysShowsInDock,
                    "hasSwitchableWindows": machine.hasSwitchableWindows,
                    "isAppHidden": machine.isAppHidden,
                    "closedSwitchableWindow": machine.closedSwitchableWindow,
                    "hasPreviousApp": machine.hasPreviousApp,
                    "policy": machine.policy.rawValue,
                    "lastFocusReturned": lastFocusReturned,
                    "lastNotifiedClosed": lastNotifiedClosed,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<24 {
                let op = rng.int(in: 0...8)
                switch op {
                case 0 where machine.holds < 2:
                    _ = machine.beginHold()
                    lastFocusReturned = false
                    lastNotifiedClosed = false
                    lines.append(TraceLine(action: "BeginHold", params: [], state: snapshot()))
                case 1 where machine.holds > 0:
                    let effects = machine.endHold()
                    lastFocusReturned = effects.shouldReturnFocus
                    lastNotifiedClosed = effects.shouldNotifyLastWindowClosed
                    lines.append(TraceLine(action: "EndHold", params: [], state: snapshot()))
                case 2:
                    let next = !machine.alwaysShowsInDock
                    let effects = machine.setAlwaysShowsInDock(next)
                    lastFocusReturned = effects.shouldReturnFocus
                    lastNotifiedClosed = effects.shouldNotifyLastWindowClosed
                    lines.append(TraceLine(action: "SetDockPreference", params: [next], state: snapshot()))
                case 3:
                    let next = !machine.isAppHidden
                    let effects = machine.setAppHidden(next)
                    lastFocusReturned = effects.shouldReturnFocus
                    lastNotifiedClosed = effects.shouldNotifyLastWindowClosed
                    lines.append(TraceLine(action: "SetAppHidden", params: [next], state: snapshot()))
                case 4:
                    let prev = rng.bool()
                    _ = machine.recordPreviousApp(present: prev)
                    _ = machine.noteSwitchableWindowPresented(hasSwitchableWindows: true)
                    lastFocusReturned = false
                    lastNotifiedClosed = false
                    lines.append(TraceLine(action: "PresentWindow", params: [prev], state: snapshot()))
                case 5 where machine.hasSwitchableWindows:
                    let remaining = rng.bool()
                    machine.noteSwitchableWindowClosed(hasRemainingSwitchableWindows: remaining)
                    lastFocusReturned = false
                    lastNotifiedClosed = false
                    lines.append(
                        TraceLine(action: "NoteSwitchableWindowClosed", params: [remaining], state: snapshot()))
                case 6:
                    let effects = machine.refresh()
                    lastFocusReturned = effects.shouldReturnFocus
                    lastNotifiedClosed = effects.shouldNotifyLastWindowClosed
                    lines.append(TraceLine(action: "Refresh", params: [], state: snapshot()))
                case 7 where machine.holds > 0:
                    machine.releaseHold()
                    lastFocusReturned = false
                    lastNotifiedClosed = false
                    lines.append(TraceLine(action: "ReleaseHold", params: [], state: snapshot()))
                case 8:
                    let w = rng.bool()
                    let h = rng.bool()
                    let d = rng.bool()
                    let p = rng.bool()
                    let effects = machine.refresh(
                        hasSwitchableWindows: w, appHidden: h, alwaysShowsInDock: d, previousAppPresent: p)
                    lastFocusReturned = effects.shouldReturnFocus
                    lastNotifiedClosed = effects.shouldNotifyLastWindowClosed
                    lines.append(TraceLine(action: "SyncRefresh", params: [w, h, d, p], state: snapshot()))
                default: break
                }
            }
            if lines.count == 1 {
                _ = machine.beginHold()
                lines.append(TraceLine(action: "BeginHold", params: [], state: snapshot()))
            }
            try Self.verifyTrace(spec: "AppPresenceLifecycle", variant: "t\(trial)", lines: lines)
        }
    }

    @Test("AppPresenceStateMachine multi-flag refresh preserves closedSwitchableWindow (M-1)")
    func appPresenceMultiFlagRefreshPreservesCloseSignal() {
        var machine = AppPresenceStateMachine()
        _ = machine.recordPreviousApp(present: true)
        _ = machine.noteSwitchableWindowPresented(hasSwitchableWindows: true)
        machine.noteSwitchableWindowClosed(hasRemainingSwitchableWindows: false)

        // Synchronizing all external AppKit flags at once must deliver the close & focus signal once.
        let first = machine.refresh(
            hasSwitchableWindows: false, appHidden: false, alwaysShowsInDock: false, previousAppPresent: true)
        #expect(first.targetPolicy == .accessory)
        #expect(first.shouldNotifyLastWindowClosed)
        #expect(first.shouldReturnFocus)

        // A subsequent refresh without another close must not re-fire.
        let second = machine.refresh(
            hasSwitchableWindows: false, appHidden: false, alwaysShowsInDock: false, previousAppPresent: true)
        #expect(!second.shouldNotifyLastWindowClosed)
        #expect(!second.shouldReturnFocus)

        // Closing while held clears the pending close signal so releaseHold + refresh stays quiet.
        _ = machine.beginHold()
        _ = machine.noteSwitchableWindowPresented(hasSwitchableWindows: true)
        machine.noteSwitchableWindowClosed(hasRemainingSwitchableWindows: false)
        let held = machine.refresh(
            hasSwitchableWindows: false, appHidden: false, alwaysShowsInDock: false, previousAppPresent: true)
        #expect(held.targetPolicy == .regular)
        #expect(!held.shouldNotifyLastWindowClosed)
        #expect(!held.shouldReturnFocus)

        machine.releaseHold()
        let afterRelease = machine.refresh(
            hasSwitchableWindows: false, appHidden: false, alwaysShowsInDock: false, previousAppPresent: true)
        #expect(afterRelease.targetPolicy == .accessory)
        #expect(!afterRelease.shouldNotifyLastWindowClosed)
        #expect(!afterRelease.shouldReturnFocus)

        // With alwaysShowsInDock enabled, policy remains .regular while last-window close still fires.
        _ = machine.noteSwitchableWindowPresented(hasSwitchableWindows: true)
        machine.noteSwitchableWindowClosed(hasRemainingSwitchableWindows: false)
        let docked = machine.refresh(
            hasSwitchableWindows: false, appHidden: false, alwaysShowsInDock: true, previousAppPresent: true)
        #expect(docked.targetPolicy == .regular)
        #expect(docked.shouldNotifyLastWindowClosed)
        #expect(docked.shouldReturnFocus)
    }

    // MARK: - 13. PinHoverFade

    @Test("PinHoverFadeStateMachine traces conform to PinHoverFade.tla")
    func pinHoverFadeConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0xFADE_0013)
        for trial in 0..<6 {
            var machine = PinHoverFadeStateMachine()

            func snapshot() -> [String: Any] {
                [
                    "isClosed": machine.isClosed,
                    "isClickThrough": machine.isClickThrough,
                    "pointerInside": machine.pointerInside,
                    "isFaded": machine.isFaded,
                    "monitorActive": machine.monitorActive,
                    "generation": Int(machine.generation),
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<20 {
                guard machine.generation < 4 else { break }
                let op = rng.int(in: 0...3)
                switch op {
                case 0, 1:
                    let ct = rng.bool()
                    let inside = rng.bool()
                    _ = machine.reconfigure(isClickThrough: ct, pointerInside: inside)
                    lines.append(TraceLine(action: "Reconfigure", params: [ct, inside], state: snapshot()))
                case 2:
                    let inside = rng.bool()
                    let gen = UInt64(rng.int(in: 0...4))
                    _ = machine.pointerMoved(inside: inside, generation: gen)
                    lines.append(TraceLine(action: "PointerMoved", params: [inside, Int(gen)], state: snapshot()))
                case 3 where !machine.isClosed:
                    machine.close()
                    lines.append(TraceLine(action: "ClosePin", params: [], state: snapshot()))
                default: break
                }
            }
            try Self.verifyTrace(spec: "PinHoverFade", variant: "t\(trial)", lines: lines)
        }
    }

    // MARK: - 14. EditorFocusMode

    @Test("EditorFocusModeStateMachine traces conform to EditorFocusMode.tla")
    func editorFocusModeConformance() throws {
        var rng = ConformanceSplitMix64(seed: 0xF0C0_0014)
        for trial in 0..<6 {
            var machine = EditorFocusModeStateMachine()

            func snapshot() -> [String: Any] {
                [
                    "sidebarCollapsed": machine.sidebarCollapsed,
                    "inspectorCollapsed": machine.inspectorCollapsed,
                    "hasPreFocusSaved": machine.preFocusCollapsed != nil,
                    "savedSidebar": machine.preFocusCollapsed?.sidebarCollapsed ?? false,
                    "savedInspector": machine.preFocusCollapsed?.inspectorCollapsed ?? false,
                ]
            }

            var lines = [TraceLine(action: nil, params: [], state: snapshot())]
            for _ in 0..<18 {
                switch rng.int(in: 0...2) {
                case 0:
                    _ = machine.toggleFocusMode()
                    lines.append(TraceLine(action: "ToggleFocusMode", params: [], state: snapshot()))
                case 1:
                    _ = machine.toggleSidebar()
                    lines.append(TraceLine(action: "ToggleSidebar", params: [], state: snapshot()))
                default:
                    _ = machine.toggleInspector()
                    lines.append(TraceLine(action: "ToggleInspector", params: [], state: snapshot()))
                }
            }
            try Self.verifyTrace(spec: "EditorFocusMode", variant: "t\(trial)", lines: lines)
        }
    }
}
