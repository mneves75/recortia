import AppKit
import Features
import MacPlatform
import SwiftUI
import os

/// Menu-bar app (LSUIElement) that joins ⌘Tab and the Dock while a window is open (ADR-007).
/// Relaunching reuses this process; Settings stays reachable from the menu when no window is open,
/// and from opening Recortia again when the person hides the menu-bar icon.
@main
struct RecortiaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The menu-bar icon is owned in AppKit (`StatusBarController` / `NSStatusItem`) so closing
        // all windows or toggling icon visibility never tears down the SwiftUI scene graph.
        // Settings is an AppKit window (`SettingsWindowController`) reached through `.appSettings`
        // below, so this empty scene never opens a window of its own.
        Settings { EmptyView() }
            // The app menu is visible while Recortia is regular (ADR-007).
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button(AppCommand.settings.title) { appDelegate.model.showSettings() }
                        .keyboardShortcut(",")
                }
                // The editor's commands act on the key editor window only; File › Close acts on any
                // closable key window, Close All Windows closes every open window, and Open/Paste
                // open a new editor.
                EditorMenuCommands(commands: .shared, app: appDelegate.model)
                ReopenMenuCommands(state: appDelegate.model.reopenMenu, app: appDelegate.model)
                LibraryMenuCommands(app: appDelegate.model)
                PinMenuCommands(state: appDelegate.model.pinMenu, app: appDelegate.model)
                CommandGroup(replacing: .help) {}
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let integrity = KeychainPreferenceIntegrity()
    let model: AppModel
    private var statusBar: StatusBarController?
    /// Keeps global hotkeys responsive while idle with zero windows open without preventing idle
    /// system sleep. The scenario runner holds it too: App Nap stalled its runs behind a locked screen.
    private var hotkeyActivity: (any NSObjectProtocol)?
    #if RECORTIA_E2E
        private let e2eRequest: E2ELaunchRequest
        private let e2eHarness: E2EHarness?
    #endif

    override init() {
        #if RECORTIA_E2E
            // The E2E binary exists only for the scenario runner and its probe processes: it never
            // reads or writes the user's preferences or keychain, whatever it was launched with,
            // and it refuses to launch at all without a valid runner or probe request.
            e2eRequest = E2ERunner.admit()
            e2eHarness = E2ERunner.prepare(e2eRequest)
            let scenarioModel = e2eHarness?.app
            let settings = SettingsStore.e2eInMemory()
        #else
            let scenarioModel: AppModel? = nil
            let settings = SettingsStore(storage: UserDefaults.standard, integrity: integrity)
        #endif
        model =
            scenarioModel
            ?? AppModel.live(
                settings: settings, services: .live(settings: settings), shortcutRegistry: KeyboardShortcutsRegistry())
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hotkeyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Global hotkey responsiveness")
        #if RECORTIA_E2E
            // Only in the RecortiaE2E target: the admitted request (the scenario runner in
            // RecortiaApp/E2E, or one of its probes) replaces the normal launch.
            E2ERunner.start(e2eRequest, harness: e2eHarness)
        #else
            integrity.prepare()
            ShortcutDefaults.seedIfNeeded(isNewInstall: !model.settings.preferences.hasCompletedOnboarding)
            statusBar = StatusBarController(model: model)
            let kind = LaunchKind(openEvent: NSAppleEventManager.shared().currentAppleEvent)
            // Content-free: lets a real login confirm whether macOS marks Open at login (ADR-007).
            Logger(subsystem: "dev.mvneves.Recortia", category: "launch").notice(
                "launch kind: \(String(describing: kind), privacy: .public)")
            model.launch(kind: kind)
            model.settings.prewarmExportCapabilities()
        #endif
    }

    /// Open With, a drop on the Dock icon and `open -a` (FR-03). A cold launch delivers this before
    /// `applicationDidFinishLaunching`; the model keeps the files until launch wires the editors.
    func application(_ application: NSApplication, open urls: [URL]) {
        #if RECORTIA_E2E
            E2ERunner.openFiles?(urls)
        #else
            model.openFiles(urls)
        #endif
    }

    /// Closing the last window never auto-terminates Recortia at the AppKit level; optional quit
    /// when `keepsRunningInMenuBar` is off is owned explicitly by `QuitAfterLastWindow`.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.shouldTerminate() ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let activity = hotkeyActivity {
            ProcessInfo.processInfo.endActivity(activity)
            hotkeyActivity = nil
        }
        statusBar?.invalidate()
        statusBar = nil
        model.willTerminate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        model.handleReopen(hasVisibleWindows: flag)
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        StatusBarController.makeDockMenu(for: model)
    }
}
