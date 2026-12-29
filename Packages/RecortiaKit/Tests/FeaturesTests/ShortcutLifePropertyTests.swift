import Domain
import Testing

@testable import Features

/// Global shortcuts in a random week: the person assigns keys, macOS and other apps claim them and let them
/// go, menus drop registrations, keys are pressed. The model is called as `AppModel` calls it.
///
/// A press runs one command at most and none when macOS uses the same keys. A shortcut with nothing in its
/// way works again by itself, and one that does not work says so.
@Suite("A shortcut works, or says what is in its way (ADR-005)")
@MainActor
struct ShortcutLifePropertyTests {
    @Test("Whatever happens to the keys, no press runs two things and no free shortcut stays dead", arguments: 0..<4)
    func randomWeeks(group: Int) {
        var counts: [Desk.Event: Int] = [:]
        var ran = 0
        for seed in group * 100..<(group + 1) * 100 {
            var random = SplitMix64(seed: UInt64(seed))
            let desk = Desk()
            var story: [Desk.Event] = []
            for _ in 0..<40 {
                let event = Desk.Event.often.randomElement(using: &random) ?? .press
                story.append(event)
                counts[event, default: 0] += 1
                if let problem = desk.perform(event, using: &random) ?? desk.problem {
                    Issue.record("seed \(seed): \(problem) after \(story)")
                    return
                }
            }
            ran += desk.ran
        }
        #expect(counts.count == Desk.Event.allCases.count && ran > 100, "\(ran) commands ran, \(counts)")
    }
}

@MainActor
private final class Desk: ShortcutRegistry {
    enum Event: CaseIterable {
        case assign, clear, press
        case systemTakes, systemFrees, otherAppTakes, otherAppFrees
        /// A menu closes, and the app looks again on the next turn.
        case menuCloses
        case comesToFront

        /// Most of the time the person has shortcuts and uses them.
        static let often = allCases + [.assign, .assign, .press, .press, .press]
    }

    private let names = ["region", "window", "display", "text"]
    private var keys: [String: Int] = [:]
    private var system: Set<Int> = [1]
    private var otherApp: Set<Int> = []
    private var registered: Set<String> = []
    private lazy var model = ShortcutStatusModel(registry: self, names: names)
    private var isWatching = false
    private(set) var ran = 0

    init() {
        model.onRegistrationUnavailable = { [weak self] in self?.isWatching = true }
        model.refreshAll()
    }

    // MARK: What the shortcut library and macOS answer

    func keys(ofShortcutNamed name: String) -> AnyHashable? { keys[name] }
    func isTakenBySystem(shortcutNamed name: String) -> Bool { keys[name].map(system.contains) ?? false }
    func canRegister(shortcutNamed name: String) -> Bool { registered.contains(name) }
    func setRegistered(_ isOn: Bool, shortcutNamed name: String) {
        guard isOn, let key = keys[name], !otherApp.contains(key) else {
            registered.remove(name)
            return
        }
        registered.insert(name)
    }

    // MARK: The week

    func perform(_ event: Event, using random: inout SplitMix64) -> String? {
        let key = Int.random(in: 0..<4, using: &random)
        let name = names.randomElement(using: &random) ?? names[0]
        switch event {
        case .assign: model.reassign { keys[name] = key }
        case .clear: model.reassign { keys[name] = nil }
        case .press: return press(keys[name] ?? key)
        case .systemTakes: system.insert(key)
        case .systemFrees: system.remove(key)
        case .otherAppTakes:
            if !names.contains(where: { registered.contains($0) && keys[$0] == key }) { otherApp.insert(key) }
        case .otherAppFrees: otherApp.remove(key)
        case .menuCloses:
            // The library takes its keys back one by one; another app can be faster.
            if registered.contains(name), let lost = keys[name], Bool.random(using: &random) {
                registered.remove(name)
                otherApp.insert(lost)
            }
            model.refreshAll()
        case .comesToFront: model.refreshAll()
        }
        // The watch that `onRegistrationUnavailable` starts, every few seconds until nothing needs it.
        if isWatching {
            model.retryUnavailable()
            isWatching = model.needsRegistrationRetry
        }
        return nil
    }

    private func press(_ key: Int) -> String? {
        let isSystems = system.contains(key)
        let commands = names.filter { registered.contains($0) && keys[$0] == key }.filter(model.admitPress(named:))
        ran += commands.count
        if isSystems, !commands.isEmpty { return "macOS and \(commands) both answer key \(key)" }
        return commands.count > 1 ? "key \(key) runs \(commands)" : nil
    }

    /// What the person would notice now.
    var problem: String? {
        for (index, name) in names.enumerated() {
            guard let key = keys[name] else { continue }
            let owner = names[..<index].first { keys[$0] == key }
            let isFree = !system.contains(key) && !otherApp.contains(key) && owner == nil
            if isFree, !registered.contains(name) { return "\(name) is dead, and nothing uses key \(key)" }
            if model.state(of: name) == .active, !registered.contains(name) { return "\(name) is called active" }
        }
        return nil
    }
}
