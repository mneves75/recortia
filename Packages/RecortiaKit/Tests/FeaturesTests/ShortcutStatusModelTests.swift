import Testing

@testable import Features

// Failure modes of default global shortcuts (ADR-005), written before the implementation:
//  1. macOS and Recortia both react to one key press: a shortcut macOS claims is held (never
//     registered), and a press that arrives while macOS claims it does nothing.
//  2. A held default stays silent after the user turns the macOS shortcut off: refreshing
//     registers it again, and the model says when it still needs watching.
//  3. Seeding overwrites a user's shortcut, revives a cleared one, or gives two Recortia commands
//     the same keys (two actions per press).
//  4. Another app holds the combination: registration fails and is reported, never claimed.
@Suite("Global shortcut status and defaults (FR-01, ADR-005)")
@MainActor
struct ShortcutStatusModelTests {
    private let names = ["captureRegion", "captureDisplay", "captureWindow"]

    @Test("A transient registration failure on the third activation recovers without another activation")
    func retryFailedRegistrations() {
        let registry = FakeShortcutRegistry(assigned: Set(names))
        let model = ShortcutStatusModel(registry: registry, names: names)
        model.refreshAll()
        model.refreshAll()
        var notified = false
        model.onRegistrationUnavailable = { notified = true }
        registry.failing = ["captureDisplay"]
        model.refreshAll()
        #expect(model.state(of: "captureDisplay") == .failed)
        #expect(notified && model.needsRegistrationRetry)
        #expect(!model.isHoldingAny)
        let previous = registry.probed
        registry.failing = []
        model.retryUnavailable()
        #expect(model.state(of: "captureDisplay") == .active)
        #expect(!model.needsRegistrationRetry)
        #expect(registry.probed == previous + ["captureDisplay"])
    }

    @Test("Registration failures are tracked per name")
    func registrationFailure() {
        let registry = FakeShortcutRegistry(assigned: ["captureRegion", "captureWindow"])
        registry.failing = ["captureRegion"]
        let model = ShortcutStatusModel(registry: registry, names: names)
        model.refreshAll()
        #expect(model.state(of: "captureRegion") == .failed)
        #expect(model.state(of: "captureWindow") == .active)
        #expect(model.state(of: "captureDisplay") == .unassigned)

        registry.assigned.remove("captureRegion")
        model.refresh(named: "captureRegion")
        #expect(model.state(of: "captureRegion") == .unassigned)
    }

    @Test("Reassignment suspends handlers before changing stored keys, then restores only safe keys")
    func reassignmentOrder() {
        let registry = FakeShortcutRegistry(assigned: ["captureRegion", "captureDisplay"])
        let model = ShortcutStatusModel(registry: registry, names: names)
        model.refreshAll()
        #expect(registry.registered["captureRegion"] == true)

        var changedWhileSuspended = false
        model.reassign {
            changedWhileSuspended = names.allSatisfy { registry.registered[$0] == false }
            registry.takenBySystem = ["captureRegion"]
        }

        #expect(changedWhileSuspended)
        #expect(registry.registered["captureRegion"] == false)
        #expect(model.state(of: "captureRegion") == .heldBySystem)
        #expect(registry.registered["captureDisplay"] == true)
        #expect(model.assignmentRevision == 1)
    }

    @Test("Every path that holds a shortcut reports it, so the caller starts watching")
    func holdingIsReported() {
        let registry = FakeShortcutRegistry(assigned: ["captureRegion"])
        let model = ShortcutStatusModel(registry: registry, names: names)
        var reports = 0
        model.onRegistrationUnavailable = { reports += 1 }
        model.refreshAll()
        #expect(reports == 0)

        registry.takenBySystem = ["captureRegion"]  // e.g. a recording forced onto macOS's keys
        model.refresh(named: "captureRegion")
        #expect(reports == 1)
        #expect(!model.admitPress(named: "captureRegion"))
        #expect(reports == 2)
    }

    @Test("Watching a held shortcut re-checks only held ones, never re-probing active registrations")
    func refreshHeldTouchesOnlyHeld() {
        let registry = FakeShortcutRegistry(assigned: ["captureRegion", "captureDisplay"])
        registry.takenBySystem = ["captureRegion"]
        let model = ShortcutStatusModel(registry: registry, names: names)
        model.refreshAll()
        let probesBefore = registry.probed

        model.retryUnavailable()
        #expect(registry.probed == probesBefore)
        #expect(model.state(of: "captureRegion") == .heldBySystem)

        registry.takenBySystem = []
        model.retryUnavailable()
        #expect(model.state(of: "captureRegion") == .active)
        #expect(registry.probed == probesBefore + ["captureRegion"])
        #expect(!model.isHoldingAny)
    }

    @Test("Of two commands on the same keys only the first is registered, until one of them gets other keys")
    func sharedKeys() {
        let registry = FakeShortcutRegistry(assigned: Set(names))
        registry.sharing = ["captureWindow": "captureRegion"]
        let model = ShortcutStatusModel(registry: registry, names: names)
        model.refreshAll()
        #expect(names.map { registry.registered[$0] } == [true, true, false])
        #expect(model.state(of: "captureRegion") == .active)

        model.reassign { registry.sharing = [:] }
        #expect(names.allSatisfy { registry.registered[$0] == true && model.state(of: $0) == .active })
    }

    @Test("An unassigned shortcut is left registrable so a new recording works at once")
    func unassignedStaysRegistrable() {
        let registry = FakeShortcutRegistry(assigned: [])
        let model = ShortcutStatusModel(registry: registry, names: names)
        model.refreshAll()
        #expect(names.allSatisfy { model.state(of: $0) == .unassigned })
        #expect(names.allSatisfy { registry.registered[$0] == true })
    }

    @Test("Defaults go only to unassigned commands, once, never onto keys already in use")
    func seedingPlan() {
        let defaults = [
            DefaultShortcut(name: "captureDisplay", shortcut: "⇧⌘3"),
            DefaultShortcut(name: "captureRegion", shortcut: "⇧⌘4"),
            DefaultShortcut(name: "captureMenu", shortcut: "⇧⌘5"),
        ]
        func seed(_ assigned: [String: String], offered: Set<String> = []) -> [String] {
            ShortcutDefaultsPlan.defaultsToSeed(defaults, assigned: assigned, alreadyOffered: offered).map(\.name)
        }
        #expect(seed([:]) == ["captureDisplay", "captureRegion", "captureMenu"])
        #expect(seed([:], offered: ["captureDisplay", "captureRegion", "captureMenu"]).isEmpty)
        #expect(seed(["captureRegion": "⌥⌘R"]) == ["captureDisplay", "captureMenu"])
        #expect(seed(["captureWindow": "⇧⌘4"]) == ["captureDisplay", "captureMenu"])
        // A default added in a later version is offered once; ones the user cleared never return.
        #expect(seed([:], offered: ["captureDisplay", "captureRegion"]) == ["captureMenu"])
    }

}
