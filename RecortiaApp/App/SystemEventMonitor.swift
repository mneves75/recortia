import AppKit

/// Forwards system events that must stop capture immediately (FR-02, FR-10, PERM-02): display
/// reconfiguration, screen lock, sleep, and the user session becoming inactive (fast user switching).
/// Observation only; nothing here polls or records input.
final class SystemEventMonitor {
    enum Event: Equatable {
        case displaysChanged
        case screenLocked
        case sleeping
    }

    private let handler: (Event) -> Void
    private var tokens: [(NotificationCenter, any NSObjectProtocol)] = []
    private var distributedObservers: [ImmediateDistributedObserver] = []

    init(handler: @escaping (Event) -> Void) {
        self.handler = handler
    }

    func start() {
        guard tokens.isEmpty, distributedObservers.isEmpty else { return }
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, .displaysChanged)
        observeDistributed(
            DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"), .screenLocked)
        observe(
            NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidResignActiveNotification, .screenLocked)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification, .sleeping)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidSleepNotification, .sleeping)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ event: Event) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handler(event) }
        }
        tokens.append((center, token))
    }

    private func observeDistributed(
        _ center: DistributedNotificationCenter, _ name: Notification.Name, _ event: Event
    ) {
        let observer = ImmediateDistributedObserver(center: center, name: name) { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handler(event) }
            } else {
                Task { @MainActor [weak self] in self?.handler(event) }
            }
        }
        distributedObservers.append(observer)
    }
}

private nonisolated final class ImmediateDistributedObserver: NSObject {
    private let center: DistributedNotificationCenter
    private let onFire: @Sendable () -> Void

    init(center: DistributedNotificationCenter, name: Notification.Name, onFire: @escaping @Sendable () -> Void) {
        self.center = center
        self.onFire = onFire
        super.init()
        center.addObserver(
            self, selector: #selector(handleNotification(_:)), name: name, object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    @objc private func handleNotification(_ notification: Notification) {
        onFire()
    }

    deinit {
        center.removeObserver(self)
    }
}
