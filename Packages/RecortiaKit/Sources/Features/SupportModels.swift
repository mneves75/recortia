import Foundation
import Observation

/// Launch-at-login state as the system reports it; off until the user selects it (FR-01).
@MainActor
@Observable
public final class LoginItemModel {
    public private(set) var isEnabled: Bool
    public private(set) var lastErrorOccurred = false
    @ObservationIgnored private let service: any LoginItemService
    /// The state the failed request asked for; a refresh that finds it clears the warning.
    @ObservationIgnored private var failedRequest: Bool?

    public init(service: any LoginItemService) {
        self.service = service
        isEnabled = service.isEnabled
    }

    public func setEnabled(_ enabled: Bool) {
        do {
            try service.setEnabled(enabled)
            failedRequest = nil
        } catch {
            failedRequest = enabled
        }
        lastErrorOccurred = failedRequest != nil
        isEnabled = service.isEnabled
    }

    public func refresh() {
        isEnabled = service.isEnabled
        if failedRequest == isEnabled {
            failedRequest = nil
            lastErrorOccurred = false
        }
    }
}

/// Recognition languages discovered at runtime (FR-08); nothing is assumed to be installed.
@MainActor
@Observable
public final class OCRLanguagesModel {
    public enum State: Hashable, Sendable {
        case notLoaded
        case loading
        case loaded([Locale.Language])
        case unavailable
    }

    public private(set) var state: State = .notLoaded
    @ObservationIgnored private let service: any TextRecognitionService

    public init(service: any TextRecognitionService) {
        self.service = service
    }

    public func load() async {
        state = .loading
        let languages = await service.supportedLanguages()
        state = languages.isEmpty ? .unavailable : .loaded(languages)
    }
}

/// Where one global shortcut stands (FR-01, ADR-005).
public enum ShortcutState: Hashable, Sendable {
    case unassigned
    /// Registered with the system and handled by Recortia.
    case active
    /// An enabled macOS shortcut uses the same keys; Recortia keeps it unregistered until the user
    /// turns the macOS one off, so one key press never drives both.
    case heldBySystem
    /// An earlier Recortia command, named here, uses the same keys and keeps them.
    case usedBy(String)
    /// The system refused the registration (another app may hold it).
    case failed
}

/// Global shortcut status per shortcut name, for Settings, onboarding, and the menu (FR-01). It
/// also decides which shortcuts are registered: one that macOS claims is held. Detection is
/// best-effort: other apps' shortcuts cannot all be known.
@MainActor
@Observable
public final class ShortcutStatusModel {
    public private(set) var states: [String: ShortcutState] = [:]
    public private(set) var assignmentRevision = 0
    @ObservationIgnored private let registry: any ShortcutRegistry
    @ObservationIgnored private let names: [String]
    /// Starts the retry watch for a system conflict or a failed registration.
    @ObservationIgnored public var onRegistrationUnavailable: (() -> Void)?
    /// Called when the person looks at shortcut settings, so a held key they free next is
    /// noticed quickly instead of at the watch's backed-off interval.
    @ObservationIgnored public var onAttention: (() -> Void)?

    public init(registry: any ShortcutRegistry, names: [String]) {
        self.registry = registry
        self.names = names
    }

    public func state(of name: String) -> ShortcutState { states[name] ?? .unassigned }
    /// True while a shortcut waits for macOS to let its keys go, so the caller keeps checking.
    public var isHoldingAny: Bool { states.values.contains(.heldBySystem) }

    public var needsRegistrationRetry: Bool { isHoldingAny || states.values.contains(.failed) }

    public func refreshAll() {
        for name in names { refresh(named: name) }
    }

    /// The shortcut settings became visible: re-check now and resume quick checks.
    public func noteUserAttention() {
        refreshAll()
        onAttention?()
    }

    /// Keep the old and new combinations unregistered while assignments are changed. The
    /// shortcut library registers a new stored combination synchronously if its handler is active.
    public func reassign(_ change: () -> Void) {
        for name in names { registry.setRegistered(false, shortcutNamed: name) }
        change()
        refreshAll()
        assignmentRevision += 1
    }

    /// Re-checks only held and failed shortcuts during the periodic watch. Active
    /// registrations are left alone.
    public func retryUnavailable() {
        for name in names where states[name] == .heldBySystem || states[name] == .failed { refresh(named: name) }
    }

    /// Re-reads one shortcut (after a recording, a reset, or a System Settings change) and
    /// registers or holds it.
    public func refresh(named name: String) {
        let state: ShortcutState
        let keys = registry.keys(ofShortcutNamed: name)
        let earlier = names.prefix { $0 != name }
        if keys == nil {
            registry.setRegistered(true, shortcutNamed: name)
            state = .unassigned
        } else if let owner = earlier.first(where: { registry.keys(ofShortcutNamed: $0) == keys }) {
            // The shortcut library runs every registered command that shares the pressed keys.
            registry.setRegistered(false, shortcutNamed: name)
            state = .usedBy(owner)
        } else if registry.isTakenBySystem(shortcutNamed: name) {
            registry.setRegistered(false, shortcutNamed: name)
            state = .heldBySystem
        } else {
            registry.setRegistered(true, shortcutNamed: name)
            state = registry.canRegister(shortcutNamed: name) ? .active : .failed
        }
        if states[name] != state { states[name] = state }
        if state == .heldBySystem || state == .failed { onRegistrationUnavailable?() }
    }

    /// Called when the shortcut fires. A press that arrives while macOS also claims the keys (the
    /// user turned its shortcut back on) does nothing, and the shortcut is held from then on.
    public func admitPress(named name: String) -> Bool {
        guard registry.isTakenBySystem(shortcutNamed: name) else { return true }
        refresh(named: name)
        return false
    }
}

/// One command's default key combination (ADR-005), generic over the combination type so the
/// plan stays free of the shortcut library.
public struct DefaultShortcut<Shortcut: Hashable>: Hashable {
    public let name: String
    public let shortcut: Shortcut

    public init(name: String, shortcut: Shortcut) {
        self.name = name
        self.shortcut = shortcut
    }
}

public enum ShortcutDefaultsPlan {
    /// The defaults to apply: those not yet offered, only to a command without a shortcut, and
    /// never onto keys another command already uses. The caller decides when to seed and records
    /// the offers, so a default the user cleared is not seeded again.
    public static func defaultsToSeed<Shortcut: Hashable>(
        _ defaults: [DefaultShortcut<Shortcut>], assigned: [String: Shortcut], alreadyOffered: Set<String>
    ) -> [DefaultShortcut<Shortcut>] {
        var inUse = Set(assigned.values)
        var seeded: [DefaultShortcut<Shortcut>] = []
        for entry in defaults
        where !alreadyOffered.contains(entry.name) && assigned[entry.name] == nil && !inUse.contains(entry.shortcut) {
            inUse.insert(entry.shortcut)
            seeded.append(entry)
        }
        return seeded
    }

    /// Every command back to the table: its default, or no shortcut.
    public static func restored<Shortcut: Hashable>(
        names: [String], defaults: [DefaultShortcut<Shortcut>]
    ) -> [String: Shortcut?] {
        var result: [String: Shortcut?] = [:]
        for name in names {
            // `updateValue`, not subscript assignment: assigning nil would drop the key.
            result.updateValue(defaults.first { $0.name == name }?.shortcut, forKey: name)
        }
        return result
    }
}
