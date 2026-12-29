import AppKit
import Domain
import Features
import KeyboardShortcuts
import MacPlatform
import Observation
import UniformTypeIdentifiers

struct FeatureModels {
    let services: AppServices
    let capture: CaptureCoordinator
    let export: ExportCoordinator
    let importer: ImportCoordinator
    let scroll: ScrollSessionModel
    let pins: PinsModel
    let quickActions: QuickActionsModel
    let ocrLanguages: OCRLanguagesModel
    let loginItem: LoginItemModel
    /// Check for Updates… and its Settings toggle (FP-024).
    let updater: UpdaterModel
    /// Reopen Closed Capture: filled only by closing an editor window.
    let closedCapture: ClosedCaptureSlot
    /// Nil only without a diagnostics log (previews).
    let diagnostics: DiagnosticsRecorder?

    /// The plain-text clipboard for explicit Copy actions on text (recognized text, an upload link).
    let textClipboard: any TextClipboardService

    init(services: AppServices, settings: SettingsStore, textClipboard: any TextClipboardService) {
        self.services = services
        self.textClipboard = textClipboard
        let diagnostics = services.diagnosticsLog.map {
            DiagnosticsRecorder(log: $0, settings: settings, clock: services.clock, versions: .current)
        }
        self.diagnostics = diagnostics
        capture = CaptureCoordinator(
            capture: services.capture, permission: services.screenPermission, assets: services.assets,
            clock: services.clock, settings: settings, sound: services.captureSound,
            elements: services.interfaceElements, diagnostics: diagnostics)
        export = ExportCoordinator(
            exporter: services.exporter, clipboard: services.clipboard, files: services.files, drag: services.drag,
            printer: services.printer, folders: services.folders, clock: services.clock, settings: settings,
            upload: services.githubUpload, diagnostics: diagnostics)
        importer = ImportCoordinator(input: services.input, assets: services.assets, settings: settings)
        scroll = ScrollSessionModel(
            frames: services.scrollFrames, stitcher: services.stitcher, autoScroller: services.autoScroller,
            accessibility: services.accessibility, screenPermission: services.screenPermission,
            assets: services.assets, clock: services.clock, settings: settings, diagnostics: diagnostics)
        pins = PinsModel(renderer: services.renderer, settings: settings, export: export)
        quickActions = QuickActionsModel(
            export: export, pins: pins, renderer: services.renderer, assets: services.assets,
            folders: services.folders, settings: settings, clock: services.clock,
            textRecognition: services.textRecognition, textClipboard: textClipboard)
        ocrLanguages = OCRLanguagesModel(service: services.textRecognition)
        loginItem = LoginItemModel(service: services.loginItem)
        updater = UpdaterModel(service: services.updates, settings: settings)
        closedCapture = ClosedCaptureSlot(assets: services.assets, clock: services.clock)
    }
}

/// The composition root's shell model: owns settings, onboarding, the feature models, and the
/// AppKit presenters, and implements `AppActions` for the menu and global shortcuts.
///
/// `openDocument` receives every new document (capture, import, paste, drop, scroll) and
/// `recognizeText` receives Capture Text results. Commands that depend on an unset hook are
/// disabled.
@MainActor
@Observable
final class AppModel: AppActions {
    let settings: SettingsStore
    let onboarding: OnboardingModel
    let shortcutStatus: ShortcutStatusModel
    let features: FeatureModels
    /// Window › Unlock All Pins in the app's menu bar.
    @ObservationIgnored let pinMenu: PinMenuState
    /// File › Reopen Closed Capture in the app's menu bar.
    @ObservationIgnored let reopenMenu: ReopenMenuState
    /// Checking permission for a scrolling capture, until its selection opens or it gives up.
    private var scrollingCaptureStart: Task<Void, Never>?
    private var isChoosingImageFile = false

    var openDocument: ((DocumentSession, EditorInitialAction, _ importedFileName: String?) -> EditorModel?)?
    var recognizeText: ((DocumentSession) -> Void)?
    @ObservationIgnored private lazy var settingsWindow = SettingsWindowController(model: self)

    @ObservationIgnored private var captureUI: CaptureUIController?
    @ObservationIgnored private var scrollUI: ScrollUIController?
    @ObservationIgnored private var pinsUI: PinsUIController?
    @ObservationIgnored private var quickActionsUI: QuickActionsUIController?
    @ObservationIgnored private var captureWindowVisibility: CaptureWindowVisibility?
    @ObservationIgnored private let onboardingWindow = OnboardingWindowController()
    @ObservationIgnored private var libraryWindow: LibraryWindowController?
    @ObservationIgnored private let libraryModel = LibraryModel()
    @ObservationIgnored private var appliedLibraryBookmark: Data?
    @ObservationIgnored private var preferencesLoop: ObservationLoop?
    /// Open requests the system made before launch wired the editors, each kept apart: a cold
    /// launch by Open With, a drop on the Dock icon or `open -a` delivers them before
    /// `applicationDidFinishLaunching`.
    @ObservationIgnored private var requestsBeforeLaunch: [[URL]] = []
    @ObservationIgnored private let editors = EditorWindowManager()
    @ObservationIgnored private var systemEvents: SystemEventMonitor?
    @ObservationIgnored private var didLaunch = false
    @ObservationIgnored private lazy var captureMenu = CaptureMenuPresenter(actions: self)
    /// Retries failed registrations and checks for keys released by macOS (ADR-005).
    @ObservationIgnored private var heldShortcutWatch: Task<Void, Never>?
    @ObservationIgnored private var shortcutReleaseObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var resignObserver: (any NSObjectProtocol)?
    /// Adopts framework-made windows (About, alerts) that lack a Space policy before the app
    /// activates, so activation cannot switch Spaces (FR-01).
    @ObservationIgnored private let spacePolicy = SpacePolicyMonitor()
    @ObservationIgnored private let showMessage: @MainActor @Sendable (UserMessage, MessageTarget) -> Void
    /// The window of an open editor, for messages shown as a sheet on it.
    @ObservationIgnored var editorWindow: (EditorModel) -> NSWindow? = { _ in nil }
    /// Open editors whose edits were never copied or saved (a drag out saves; a pin does not).
    @ObservationIgnored var unexportedEditCount: () -> Int = { 0 }
    /// Asks whether to quit and discard what `QuitDiscards` describes.
    @ObservationIgnored private let confirmQuit: @MainActor (QuitDiscards) -> Bool
    /// Asks whether to open the updater's window for an update a check found.
    @ObservationIgnored private let confirmUpdate: @MainActor (UserMessage) -> Bool
    /// Normal termination (`applicationShouldTerminate` still confirms unexported edits).
    @ObservationIgnored private let requestTermination: @MainActor () -> Void
    /// Asks the person for the automatic-save folder; nil when they cancel.
    @ObservationIgnored let chooseSaveFolder: @MainActor () -> URL?
    /// Asks the person for the local-library folder; nil when they cancel.
    @ObservationIgnored let chooseLibraryFolderPanel: @MainActor () -> URL?
    /// Automatic exports from scheduling until their results were reported.
    private(set) var automaticExportsInFlight = 0
    /// Tracked pending automatic-export tasks so screen lock cancels waiting batches (SEC-07).
    @ObservationIgnored private var pendingAutomaticExports: [UUID: Task<Void, Never>] = [:]
    /// Images being opened, from their start until their refusals were reported.
    private var openRequestsInFlight = 0
    /// State machine owning the quit-after-last-window decision token so a newer close,
    /// accepted capture, or final answer invalidates stale observation re-evaluations.
    @ObservationIgnored private var quitMachine = QuitAfterLastWindowStateMachine()

    /// The app model with the real alerts, panels, clipboard and Quit.
    static func live(
        settings: SettingsStore, services: AppServices, shortcutRegistry: any ShortcutRegistry
    ) -> AppModel {
        AppModel(
            settings: settings, services: services, shortcutRegistry: shortcutRegistry,
            showMessage: { MessagePresenter.present($0, on: $1) },
            confirmQuit: { MessagePresenter.confirmDiscardOnQuit($0) },
            confirmUpdate: { MessagePresenter.confirmUpdate($0) },
            requestTermination: { NSApp.terminate(nil) },
            chooseSaveFolder: { SaveFolderPanel.choose() },
            chooseLibraryFolderPanel: { LibraryFolderPanel.choose() },
            textClipboard: PasteboardTextClipboard())
    }

    /// Nothing that reaches the person's Mac has a default here: a preview or a test that forgets to
    /// replace one does not compile.
    init(
        settings: SettingsStore, services: AppServices, shortcutRegistry: any ShortcutRegistry,
        showMessage: @escaping @MainActor @Sendable (UserMessage, MessageTarget) -> Void,
        confirmQuit: @escaping @MainActor (QuitDiscards) -> Bool,
        confirmUpdate: @escaping @MainActor (UserMessage) -> Bool,
        requestTermination: @escaping @MainActor () -> Void,
        chooseSaveFolder: @escaping @MainActor () -> URL?,
        chooseLibraryFolderPanel: @escaping @MainActor () -> URL?,
        textClipboard: any TextClipboardService
    ) {
        self.settings = settings
        self.showMessage = showMessage
        self.confirmQuit = confirmQuit
        self.confirmUpdate = confirmUpdate
        self.requestTermination = requestTermination
        self.chooseSaveFolder = chooseSaveFolder
        self.chooseLibraryFolderPanel = chooseLibraryFolderPanel
        onboarding = OnboardingModel(settings: settings)
        shortcutStatus = ShortcutStatusModel(registry: shortcutRegistry, names: ShortcutBinding.names)
        features = FeatureModels(services: services, settings: settings, textClipboard: textClipboard)
        pinMenu = PinMenuState(pins: features.pins)
        reopenMenu = ReopenMenuState(slot: features.closedCapture)
        captureWindowVisibility = CaptureWindowVisibility(capture: features.capture, scroll: features.scroll) {
            [weak self] in self?.scrollingCaptureStart != nil
        }
        spacePolicy.start()
        AppPresence.shared.start()
        applyAppPreferences()
        preferencesLoop = ObservationLoop { [weak self] in
            self?.applyAppPreferences()
        }
        // Every unavailable shortcut starts the watch, including a recording in Settings.
        shortcutStatus.onRegistrationUnavailable = { [weak self] in self?.watchHeldShortcuts() }
        shortcutStatus.onAttention = { [weak self] in self?.watchHeldShortcuts(restart: true) }
        AppPresence.shared.onLastWindowClosed = { [weak self] in self?.lastWindowClosed() }
    }

    /// Synchronizes app-level chrome preferences (`NSApp.appearance`, Dock presence, library root) with `settings`.
    func applyAppPreferences() {
        NSApp.appearance = Self.nsAppearance(for: settings.preferences.appAppearance)
        AppPresence.shared.alwaysShowsInDock = settings.preferences.alwaysShowsInDock
        // Resolving a bookmark asks the file system, so only a new bookmark pays for it.
        let bookmark = settings.preferences.libraryFolderBookmark
        guard bookmark != appliedLibraryBookmark else { return }
        let resolved = resolvedLibraryFolder()
        // A folder on a disconnected volume is tried again on the next change.
        appliedLibraryBookmark = resolved == nil ? nil : bookmark
        if libraryModel.rootURL != resolved { libraryModel.reload(root: resolved) }
    }

    static func nsAppearance(for appearance: AppAppearance) -> NSAppearance? {
        switch appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    func resolvedLibraryFolder() -> URL? {
        guard let bookmark = settings.preferences.libraryFolderBookmark else { return nil }
        var stale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        if stale,
            let renewed = try? url.bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil),
            renewed != bookmark
        {
            settings.update { $0.libraryFolderBookmark = renewed }
        }
        return url
    }

    func chooseLibraryFolder() {
        guard let folder = chooseLibraryFolderPanel() else { return }
        guard
            let bookmark = try? folder.bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        else {
            showMessage(.folderBookmarkFailed, .app)
            return
        }
        settings.update {
            $0.libraryFolderBookmark = bookmark
            $0.keepsLocalLibrary = true
        }
        if let libraryWindow { libraryWindow.present(rootURL: folder) } else { libraryModel.reload(root: folder) }
    }

    func showLibrary() {
        let controller =
            libraryWindow
            ?? LibraryWindowController(
                model: libraryModel,
                onChooseFolder: { [weak self] in self?.chooseLibraryFolder() },
                onOpenInEditor: { [weak self] url in _ = self?.open([[url]]) },
                onRevealInFinder: { url in NSWorkspace.shared.activateFileViewerSelecting([url]) })
        libraryWindow = controller
        controller.present(rootURL: resolvedLibraryFolder())
    }

    /// Saves a sanitized `ShareSnapshot` of `session` into the opt-in local library (ADR-015).
    /// Only runs when `keepsLocalLibrary` is enabled and a valid folder bookmark is resolved. With
    /// `masks` it waits for the editor's automatic masks and saves the masked capture, or nothing
    /// when masking fails. Tracked in `pendingAutomaticExports` and counted in
    /// `automaticExportsInFlight` so `QuitAfterLastWindow` waits for it like every other automatic
    /// export. The lease starts with the capture and is the only permission to write: an edit or a
    /// close in any editor of the capture, the Library turned off or moved, a screen lock and sleep
    /// each revoke it at once (`ExportCoordinator.beginLibraryCopy`). A copy that fails while it may
    /// still write is reported: often nothing else keeps the capture. `appName` is the application the
    /// capture came from, read before anything of Recortia opened.
    private final class LibraryCopyPermissionState {
        var permissionDeniedReported = false
    }

    static func shouldReportLibraryCopyFailure(leaseRevoked: Bool, permissionDeniedReported: Bool) -> Bool {
        !leaseRevoked && !permissionDeniedReported
    }

    private func archiveToLibraryIfEnabled(
        for session: DocumentSession, from appName: String?, editor: EditorModel?, masks: Bool,
        ifAllowedBy permission: (any ScreenPermissionService)? = nil,
        permissionState: LibraryCopyPermissionState = LibraryCopyPermissionState()
    ) {
        guard settings.preferences.keepsLocalLibrary else { return }
        let root = resolvedLibraryFolder()
        let options = settings.exportOptions
        let organizeByApp = settings.preferences.libraryOrganizesByApp
        let lease = features.export.beginLibraryCopy(of: session.document.id)
        let id = UUID()
        automaticExportsInFlight += 1
        pendingAutomaticExports[id] = Task { [weak self] in
            defer {
                self?.pendingAutomaticExports.removeValue(forKey: id)
                self?.automaticExportsInFlight -= 1
            }
            let failure = await self?.copyToLibrary(
                under: lease, options: options, root: root, appName: appName, organizeByApp: organizeByApp,
                ifAllowedBy: permission, permissionState: permissionState
            ) { masks ? await editor?.autoRedactionSettled() : session }
            if let self, let failure { showMessage(.libraryCopy(failure), messageTarget(for: editor)) }
        }
    }

    /// Returns what the person must hear about, once the copy no longer holds the capture's pixels.
    private func copyToLibrary(
        under lease: ExportLease, options: ExportOptions, root: URL?, appName: String?, organizeByApp: Bool,
        ifAllowedBy permission: (any ScreenPermissionService)?, permissionState: LibraryCopyPermissionState,
        source: () async -> DocumentSession?
    ) async -> ExportFailure? {
        let exporter = features.export
        defer { exporter.endLibraryCopy(lease) }
        guard let source = await source(), !lease.isRevoked else { return nil }
        // An automatic pin that lost its screen access ends the capture and says so.
        let lostAccess = {
            self.features.quickActions.lostScreenAccess(for: source.document.id) || permission?.isGranted == false
        }
        let isAllowed = { !lease.isRevoked && !lostAccess() }
        do {
            guard let root else { throw LibraryStoreError.invalidRoot }
            let snapshot = try await exporter.makeSanitizedSnapshot(for: source, options: options)
            if !lease.isRevoked, lostAccess() {
                lease.revoke()
                if !permissionState.permissionDeniedReported {
                    permissionState.permissionDeniedReported = true
                    showMessage(.capture(.permissionDenied), .app)
                }
                return nil
            }
            guard !lease.isRevoked else { return nil }
            try await libraryModel.archive(
                snapshot, in: root, appName: appName, organizeByApp: organizeByApp, lease: lease)
            return nil
        } catch let error as LibraryStoreError {
            // `saveOffMain` already checked `lease.isRevoked` at failure time; a lock during the
            // follow-up listing must not hide the write failure (`lateWithdrawalHidesFailure`).
            return permissionState.permissionDeniedReported ? nil : ExportCoordinator.libraryCopyFailure(error)
        } catch {
            return isAllowed() && !permissionState.permissionDeniedReported
                ? ExportCoordinator.libraryCopyFailure(error) : nil
        }
    }

    /// Called once from `applicationDidFinishLaunching`. Requests no permission. Opening Recortia
    /// shows onboarding or Settings, so it appears in ⌘Tab and the Dock; Open at login stays silent
    /// once onboarding is complete.
    func launch(kind: LaunchKind) {
        guard !didLaunch else { return }
        didLaunch = true
        features.diagnostics?.recordLaunch()
        features.updater.start()
        wire(features)
        registerShortcutHandlers()
        switch LaunchWindow.choose(
            onboardingPending: onboarding.shouldPresent, kind: kind, opensFiles: !requestsBeforeLaunch.isEmpty)
        {
        case .onboarding: showOnboarding()
        case .settings: showSettings()
        case .none: break
        }
        openFilesRequestedBeforeLaunch()
    }

    func showOnboarding() {
        onboardingWindow.show(onboarding: onboarding, shortcutStatus: shortcutStatus)
    }

    // MARK: AppActions

    func isEnabled(_ command: AppCommand) -> Bool {
        if AppCommand.captureModes.contains(command), scrollingCaptureStart != nil { return false }
        switch command {
        case .captureRegion, .captureDisplay, .captureWindow, .captureWithDelay:
            return openDocument != nil && !features.scroll.state.isActive
        case .scrollingCapture:
            return openDocument != nil && !features.capture.state.isActive
        case .openImage:
            return openDocument != nil && !features.importer.isImporting && !isChoosingImageFile
        case .pasteImage:
            return openDocument != nil && !features.importer.isImporting
        case .reopenClosedCapture:
            return openDocument != nil && !features.closedCapture.isEmpty
        case .closeAllWindows:
            return canCloseAllWindows
        case .repeatLastRegion:
            return features.capture.hasRepeatRegion && openDocument != nil && !features.scroll.state.isActive
        case .captureText:
            return recognizeText != nil && !features.scroll.state.isActive
        case .captureMenu:
            return AppCommand.captureModes.contains { isEnabled($0) }
        case .bringPinsForward:
            return !features.pins.pins.isEmpty
        case .closeAllPins:
            return !features.pins.pins.isEmpty || features.quickActions.isPreparingAutomaticPin
        case .unlockAllPins:
            return features.pins.hasClickThroughPin
        case .checkForUpdates:
            return features.updater.canCheck
        case .settings, .featureTour, .reportProblem, .about, .quit:
            return true
        }
    }

    func perform(_ command: AppCommand) {
        guard isEnabled(command) else { return }
        if AppCommand.captureModes.contains(command) {
            features.quickActions.cancelAutomaticPin()
            // A capture can start and cancel before an observation task re-evaluates the quit.
            quitMachine.captureStarted()
            let quickPanels = [quickActionsUI?.previewPanel, quickActionsUI?.panel].compactMap { $0 }
            captureWindowVisibility?.suspend(including: quickPanels)
        }
        switch command {
        case .captureRegion: features.capture.start(.region)
        case .captureDisplay: features.capture.start(.display)
        case .captureWindow: features.capture.start(.window)
        case .captureWithDelay: features.capture.start(.region, delaySeconds: features.capture.delayForDelayedCapture)
        case .repeatLastRegion: features.capture.start(.repeatRegion)
        case .scrollingCapture: startScrollingCapture()
        case .captureText: features.capture.start(.region, purpose: .recognizeText)
        case .captureMenu: captureMenu.present()
        case .openImage: chooseImageFile()
        case .pasteImage: importImage(from: .pasteboard)
        case .reopenClosedCapture:
            // A new editor through the normal open path; masking already settled before the close.
            if let session = features.closedCapture.take() { _ = openDocument?(session, .none, nil) }
        case .closeAllWindows:
            closeAllWindows()
        case .bringPinsForward: features.pins.bringForward()
        case .closeAllPins:
            features.quickActions.cancelAutomaticPin()
            features.pins.closeAll()
        case .unlockAllPins: features.pins.unlockAll()
        case .settings: showSettings()
        case .featureTour:
            if !onboardingWindow.isVisible { onboarding.beginTour() }
            showOnboarding()
        case .reportProblem:
            Task { await openProblemReport() }
        case .about:
            AppPresence.shared.activate()
            NSApp.orderFrontStandardAboutPanel(nil)
        case .checkForUpdates: Task { await checkForUpdates() }
        case .quit: NSApp.terminate(nil)
        }
    }

    /// Opens a sanitized GitHub issue template containing only coarse version numbers and reveals
    /// `diagnostics.log` in Finder when logging is enabled and it is a real regular file.
    private func openProblemReport() async {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = Int(info?["CFBundleVersion"] as? String ?? "") ?? 0
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osString = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let logURL =
            settings.preferences.writesDiagnosticsFile
            ? await features.services.diagnosticsLog?.revealableFileURL() : nil
        if let url = ProblemReportURL.make(
            appVersion: version, build: build, macOSVersion: osString, hasDiagnosticsLog: logURL != nil)
        {
            NSWorkspace.shared.open(url)
        }
        if let logURL {
            NSWorkspace.shared.activateFileViewerSelecting([logURL])
        }
    }

    /// Check for Updates… (FP-024): the only request a fresh install ever makes to the update feed.
    /// An update found opens the updater's own window only after the person agrees.
    func checkForUpdates() async {
        guard let result = await features.updater.check() else { return }
        switch result {
        case .noUpdate:
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            showMessage(.updateNotFound(version: version), .app)
        case .failed: showMessage(.updateCheckFailed, .app)
        case .updateAvailable(let version):
            if confirmUpdate(.updateAvailable(version: version)) { features.updater.install() }
        case .inProgress: break
        }
    }

    /// Whether the app may terminate now (`applicationShouldTerminate`). Termination never asks
    /// each editor's `windowShouldClose` or the scrolling review's, so unexported edits and a
    /// stitched capture still in review are confirmed here (FR-04, FR-10).
    func shouldTerminate() -> Bool {
        let discards = QuitDiscards(
            editedImages: unexportedEditCount(), scrollingReview: features.scroll.state == .reviewing)
        return discards.isEmpty || confirmQuit(discards)
    }

    /// `applicationWillTerminate`: discard in-memory captures and cancel any preview work.
    func willTerminate() {
        features.closedCapture.clear()
        quickActionsUI?.dismiss()
    }

    /// The person closed Recortia's last window (FR-01). With "keep running in the menu bar" off
    /// this requests normal termination, after any export in progress has finished.
    private func lastWindowClosed() {
        decideQuit(close: quitMachine.lastWindowClosed())
    }

    /// Decides now, or again whenever an input it read changes, until it quits or stays.
    private func decideQuit(close: UInt64) {
        guard close == quitMachine.openClose else { return }
        let decision = withObservationTracking {
            quitMachine.decide(
                close: close,
                keepsRunning: settings.preferences.keepsRunningInMenuBar,
                isBusy: features.export.isBusy || libraryModel.isExporting || automaticExportsInFlight > 0
                    || openRequestsInFlight > 0,
                hasWindow: AppPresence.shared.hasUserWindow,
                isCapturing: features.capture.state.isActive || features.scroll.state.isActive
                    || scrollingCaptureStart != nil)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.decideQuit(close: close) }
        }
        if decision == .quit { requestTermination() }
    }

    func report(_ message: UserMessage) {
        showMessage(message, .app)
    }

    /// The General switch and removing the icon from the menu bar both come here; the first time
    /// the icon is hidden, the person is told how to get back. Presence and quitting do not change.
    func setShowsMenuBarIcon(_ shows: Bool) {
        if settings.setShowsMenuBarIcon(shows) { showMessage(.menuBarIconHidden, .app) }
    }

    func showSettings() {
        settingsWindow.show()
    }

    /// Single observable predicate shared by File › Close All Windows, the menu-bar menu, the Dock
    /// menu, and `closeAllWindows()` execution. Disabled while capture suspension holds windows
    /// ordered out (`AppPresence.shared.isHeld`).
    private var canCloseAllWindows: Bool {
        !AppPresence.shared.isHeld
            && (!AppPresence.shared.switchableWindows.isEmpty || !features.pins.pins.isEmpty)
    }

    /// Closes every open window (editors, Settings, Library, onboarding, scrolling review, About,
    /// pins) while leaving Recortia running in the menu bar when `keepsRunningInMenuBar` is on.
    /// Editors still confirm unexported edits through `performClose(nil)`. Disabled while capture
    /// temporarily holds windows ordered out.
    func closeAllWindows() {
        guard canCloseAllWindows else { return }
        features.quickActions.cancelAutomaticPin()
        if !features.pins.pins.isEmpty { features.pins.closeAll() }
        for window in AppPresence.shared.switchableWindows where !(window is PinPanel) {
            if window.styleMask.contains(.closable) {
                window.performClose(nil)
            } else {
                window.close()
            }
        }
    }

    /// A Dock click or relaunch: restores a minimized window, else opens Settings so the app stays
    /// reachable (FR-01).
    func handleReopen(hasVisibleWindows: Bool) {
        guard !hasVisibleWindows else { return }
        if let window = AppPresence.shared.minimizedWindow {
            window.deminiaturize(nil)
        } else {
            showSettings()
        }
    }

    /// Imports a dropped or opened file; used by Open Image and by drop targets.
    func importImage(from source: ImportSource) {
        let importer = features.importer
        openRequestsInFlight += 1
        Task {
            defer { openRequestsInFlight -= 1 }
            if case .failure(let failure) = await importer.importImage(from: source) {
                showMessage(.importFailure(failure), .app)
            }
        }
    }

    /// Open With, a drop on the Dock icon and `open -a` (FR-03): one editor per file through the
    /// same admission as Open Image, and one report for every file that was refused.
    func openFiles(_ urls: [URL]) {
        guard openDocument != nil else {
            requestsBeforeLaunch.append(urls)
            return
        }
        _ = open([urls])
    }

    /// Replays, in order, the requests that arrived before the editors were wired.
    @discardableResult
    func openFilesRequestedBeforeLaunch() -> Task<Void, Never>? {
        let requests = requestsBeforeLaunch
        requestsBeforeLaunch = []
        guard !requests.isEmpty else { return nil }
        return open(requests)
    }

    private func open(_ requests: [[URL]]) -> Task<Void, Never> {
        let importer = features.importer
        // Counted until reported, so closing the first opened editor while the next file decodes
        // waits for the rest of the request instead of quitting.
        openRequestsInFlight += 1
        return Task {
            defer { openRequestsInFlight -= 1 }
            for failures in await importer.openRequests(requests) {
                if let message = UserMessage.openFailures(failures) { showMessage(message, .app) }
            }
        }
    }

    // MARK: Wiring

    func makeQuickActionsUI() -> QuickActionsUIController {
        if let quickActionsUI { return quickActionsUI }
        let controller = QuickActionsUIController(model: features.quickActions, settings: settings)
        captureWindowVisibility?.onSuspensionChange = { [weak controller] suspended in
            controller?.captureVisibilityChanged(suspended: suspended)
        }
        quickActionsUI = controller
        return controller
    }

    private func wire(_ features: FeatureModels) {
        features.capture.onCaptured = { [weak self] completion in
            self?.handleCapture(completion)
        }
        // Scrolling captures and new documents from Open, Open With, a drop or Paste have no
        // automatic export batch; masking, when on, is decided as each document is created.
        features.importer.onImported = { [weak self] session, fileName, masks in
            _ = self?.openDocument?(session, masks ? .maskSensitiveText : .none, fileName)
        }
        features.scroll.onAccepted = { [weak self] session, masks in
            _ = self?.openDocument?(session, masks ? .maskSensitiveText : .none, nil)
        }
        captureUI = CaptureUIController(coordinator: features.capture)
        scrollUI = ScrollUIController(model: features.scroll, displays: { features.services.capture.displays() })
        pinsUI = PinsUIController(
            model: features.pins,
            onCopyLink: { [weak self] url in
                guard let self, ExternalLinkPolicy.canOpen(url) else { return false }
                return self.features.textClipboard.writePlainText(url.absoluteString)
            },
            onOpenInEditor: { [weak self] pinID in
                guard let self else { return }
                Task.immediate { await self.openPinInEditor(pinID) }
            })
        _ = makeQuickActionsUI()
        features.quickActions.onOpenInEditor = { [weak self] session in
            _ = self?.openDocument?(session, .none, nil)
        }

        let services = features.services
        let environment = EditorEnvironment(
            renderer: services.renderer, export: features.export, folders: services.folders,
            textRecognition: services.textRecognition, qrDecoder: services.qrDecoder,
            sensitiveText: services.sensitiveText, assets: services.assets, input: services.input,
            pins: features.pins, textClipboard: features.textClipboard, links: WorkspaceLinkOpener(),
            settings: settings, clock: services.clock, imageImporter: features.importer.imageImporter,
            diagnostics: features.diagnostics)
        openDocument = { [editors] session, action, fileName in
            editors.open(session, environment: environment, importedFileName: fileName, initialAction: action)
        }
        editors.closedCapture = features.closedCapture
        unexportedEditCount = { [editors] in editors.unexportedEditCount }
        editorWindow = { [editors] in editors.window(for: $0) }
        let monitor = SystemEventMonitor { [weak self] in self?.handle($0) }
        monitor.start()
        systemEvents = monitor
        recognizeText = { [editors] session in
            editors.open(session, environment: environment, initialAction: .recognizeText)
        }
        prepareCaptureWindows()
    }

    func handle(_ event: SystemEventMonitor.Event) {
        features.quickActions.cancelAutomaticPin()
        switch event {
        case .displaysChanged:
            features.services.capture.invalidateContentCache()
            features.capture.displayConfigurationChanged()
            features.scroll.interrupt(because: .displayChanged)
            prepareCaptureWindows()
        case .screenLocked: stopUnattendedWork(because: .screenLocked)
        case .sleeping: stopUnattendedWork(because: .sleeping)
        }
    }

    /// What a lock and sleep both end (PERM-02): the features' work, then what only the app started.
    private func stopUnattendedWork(because cause: UnattendedWork.Cause) {
        UnattendedWork(
            capture: features.capture, scroll: features.scroll, quickActions: features.quickActions,
            export: features.export, pins: features.pins, library: libraryModel
        ).stop(because: cause, editors: editors.models)
        features.services.capture.invalidateContentCache()
        scrollingCaptureStart?.cancel()
        quickActionsUI?.dismiss()
        captureMenu.dropPendingChoice()
        CancellableModalPrompt.dropUnreadAnswers()
        cancelPendingAutomaticExports()
    }

    /// Pre-builds the windows a capture shows (A-13 step 2) on a later main-actor turn, so launch
    /// and a display change finish first.
    private func prepareCaptureWindows() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            captureUI?.prepareOverlays(features.services.capture.displays())
            editors.prepareSpare()
        }
    }

    func handleCapture(_ completion: CaptureCompletion) {
        // Decided here, synchronously, before anything else can run on the main actor: a setting
        // changed by a job queued after this belongs to the next capture (R-3, ADR-009).
        let followUp = CaptureFollowUp.decide(
            purpose: completion.purpose, preferences: settings.preferences,
            forcesMasking: settings.autoRedactsSensitiveTextEffective)
        let appName = completion.windowOwner ?? Self.menuBarAppName()
        // Retire the old capture before the visibility observer can restore its suspended panels.
        quickActionsUI?.dismiss()
        switch followUp {
        case .editor(let masks):
            let plan = features.export.automaticExportPlan()
            // Opening orders the editor window front before it returns.
            let toEditor = LatencySignposts.begin(.captureToEditor)
            let editor = openDocument?(completion.session, masks ? .maskSensitiveText : .none, nil)
            toEditor.end()
            runAutomaticExports(plan, for: completion.session, from: appName, editor: editor, masks: masks)
        case .quickActions, .pin:
            let permission = followUp == .pin ? features.services.screenPermission : nil
            presentCapture(
                completion.session, from: appName, plan: features.export.automaticExportPlan(),
                pinningIfAllowedBy: permission)
        case .recognizeText:
            recognizeText?(completion.session)
        }
    }

    /// The application whose menu bar is showing: what the person was looking at, also while Recortia's
    /// capture menu has the keyboard. Nil when that is Recortia.
    private static func menuBarAppName() -> String? {
        guard let app = NSWorkspace.shared.menuBarOwningApplication, app != .current else { return nil }
        return app.localizedName
    }

    /// Cancels every pending automatic-export task (including batches waiting on masking or an
    /// export slot) so screen lock never allows a deferred write to start later (SEC-07).
    private func cancelPendingAutomaticExports() {
        features.export.revokeLibraryCopies()
        let tasks = pendingAutomaticExports.values
        pendingAutomaticExports.removeAll()
        for task in tasks { task.cancel() }
    }

    /// The thumbnail or pin shows after the automatic batch, on the same capture.
    private func presentCapture(
        _ session: DocumentSession, from appName: String?, plan: AutomaticExportPlan,
        pinningIfAllowedBy permission: (any ScreenPermissionService)?
    ) {
        let permissionState = LibraryCopyPermissionState()
        archiveToLibraryIfEnabled(
            for: session, from: appName, editor: nil, masks: false, ifAllowedBy: permission,
            permissionState: permissionState)
        let presentation = features.quickActions.schedulePresentation(
            session, after: plan, pinningIfAllowedBy: permission)
        let id = UUID()
        automaticExportsInFlight += 1
        pendingAutomaticExports[id] = Task { [weak self] in
            defer {
                self?.pendingAutomaticExports.removeValue(forKey: id)
                self?.automaticExportsInFlight -= 1
            }
            let outcome = await withTaskCancellationHandler {
                await presentation.value
            } onCancel: {
                presentation.cancel()
            }
            if !Task.isCancelled, outcome.permissionDenied, !permissionState.permissionDeniedReported {
                permissionState.permissionDeniedReported = true
                self?.showMessage(.capture(.permissionDenied), .app)
            }
            // Always route outcomes: `.canceled` stays silent while ADR-006 post-commit
            // `.failed(.upload(.completionUnknown))`, `.failed(.leftover(...))`, and
            // `.alreadyCompleted(.uploaded(url))` remain reported even after screen lock.
            let thumbnailHoldsLink =
                self.map {
                    $0.features.quickActions.isShown
                        && $0.features.quickActions.capture?.session.document.id == session.document.id
                        && $0.features.quickActions.capture?.uploadedURL != nil
                } ?? false
            // Ordinary Automatic Pin preserves the foreground app and keyboard focus (AGENTS.md) and
            // carries the validated upload URL on the pin's nonactivating Copy Link control (G-10).
            // Use `outcome.pinCreated` directly rather than inferring from `!thumbnailHoldsLink`, so
            // closing all pins mid-render never suppresses an unheld upload-link alert.
            let pinHoldsLink =
                outcome.pinCreated && (self?.features.pins.holdsUploadedLink(for: session.document.id) ?? false)
            // Suppress upload-link alerts ONLY while a live thumbnail or live pin holds the URL
            // (never from historical `pinCreated` alone after `Close All Pins`, G-10).
            self?.reportAutomaticExport(
                outcome.exports, from: nil, thumbnailHoldsLink: thumbnailHoldsLink || pinHoldsLink,
                preservesForeground: false)
        }
    }

    /// Reopens a pin's sanitized raster in a new editor window (G-10).
    private func openPinInEditor(_ pinID: PinID) async {
        do throws(ImportFailure) {
            guard
                let session = try await features.pins.reopenSession(for: pinID, assets: features.services.assets)
            else { return }
            _ = openDocument?(session, .none, nil)
        } catch {
            showMessage(.importFailure(error), .app)
        }
    }

    /// Auto-copy/auto-save run on the fresh capture, before any later edit, and only when enabled.
    /// With an editor they run through it: on the masked document when `masks`, after the masks
    /// land, and freshness is checked against its live session, so an edit made while the export
    /// renders, or closing the editor, keeps the earlier state from being sent.
    private func runAutomaticExports(
        _ plan: AutomaticExportPlan, for session: DocumentSession, from appName: String?, editor: EditorModel?,
        masks: Bool
    ) {
        archiveToLibraryIfEnabled(for: session, from: appName, editor: editor, masks: masks)
        guard !plan.isEmpty else { return }
        let export = features.export
        let id = UUID()
        // Counted until reported, so quitting after the last window waits for the save and shows
        // its failure first.
        automaticExportsInFlight += 1
        pendingAutomaticExports[id] = Task { [weak self] in
            defer {
                self?.pendingAutomaticExports.removeValue(forKey: id)
                self?.automaticExportsInFlight -= 1
            }
            let outcomes: [ExportOutcome]
            if let editor {
                outcomes = await editor.runAutomaticExports(plan)
            } else if masks {
                // Nothing could mask this capture, so nothing exports it automatically.
                outcomes = [.failed(.maskingUnfinished)]
            } else {
                outcomes = await export.runAutomaticExports(plan, for: session, currentSession: { session })
            }
            // Always route outcomes: `.canceled` stays silent while ADR-006 post-commit
            // `.failed(.upload(.completionUnknown))`, `.failed(.leftover(...))`, and
            // `.alreadyCompleted(.uploaded(url))` remain reported even after screen lock.
            self?.reportAutomaticExport(outcomes, from: editor)
        }
    }

    /// Reports an automatic batch's results as `routeAutomaticExport` routes them. A message about
    /// an editor is a sheet on its window while the person can see it, else an app alert.
    func reportAutomaticExport(
        _ outcomes: [ExportOutcome], from editor: EditorModel?, thumbnailHoldsLink: Bool = false,
        preservesForeground: Bool = false
    ) {
        let editorOpen = editor.map { !$0.isClosed } ?? false
        let route = Self.routeAutomaticExport(
            outcomes, editorOpen: editorOpen, thumbnailHoldsLink: thumbnailHoldsLink,
            preservesForeground: preservesForeground)
        for failure in route.messages { showMessage(.export(failure), messageTarget(for: editor)) }
        for url in route.uploadAlerts { showMessage(.uploadedToGitHub(url), .app) }
        // The masking count keeps the editor's notice slot (T1 security 3C): a failure the
        // editor refuses is raised as a message, so it is never lost either.
        for outcome in route.editorNotices where editor?.reportAutomaticExport(outcome) != true {
            if case .failed(let failure) = outcome {
                showMessage(.export(failure), messageTarget(for: editor))
            } else if let url = outcome.uploadedURL {
                showMessage(.uploadedToGitHub(url), .app)
            }
        }
    }

    /// Decided when each message is shown, so an editor closed or hidden meanwhile gets an alert.
    private func messageTarget(for editor: EditorModel?) -> MessageTarget {
        guard let editor, let window = editorWindow(editor) else { return .app }
        let onScreen = window.isVisible && !window.isMiniaturized && window.isOnActiveSpace
        return MessagePlacement(editorIsOpen: !editor.isClosed, windowIsOnScreen: onScreen) == .editorSheet
            ? .sheet(window) : .app
    }

    /// Where automatic-export results are reported. The editor has one notice slot, so it shows a
    /// failure only when that is the batch's only report; otherwise failures become messages
    /// (sheets or alerts), so none is hidden behind another notice, and an upload link keeps the
    /// editor slot. When neither an open editor nor the quick-action thumbnail holds a confirmed
    /// upload link (e.g. after screen lock or editor close), the link is surfaced via `uploadAlerts`
    /// unless `preservesForeground` is set (ordinary successful Automatic Pin).
    static func routeAutomaticExport(
        _ outcomes: [ExportOutcome], editorOpen: Bool, thumbnailHoldsLink: Bool = false,
        preservesForeground: Bool = false
    ) -> (editorNotices: [ExportOutcome], messages: [ExportFailure], uploadAlerts: [URL]) {
        var failures: [ExportFailure] = []
        for case .failed(let failure) in outcomes { failures.append(failure) }
        let uploads = outcomes.filter { $0.uploadedURL != nil }
        guard editorOpen else {
            let unheldLinks = (thumbnailHoldsLink || preservesForeground) ? [] : uploads.compactMap(\.uploadedURL)
            return ([], failures, unheldLinks)
        }
        if uploads.isEmpty, failures.count == 1 { return (failures.map { .failed($0) }, [], []) }
        return (uploads, failures, [])
    }

    private func startScrollingCapture() {
        let scroll = features.scroll
        scrollingCaptureStart = Task {
            // Permission denial can leave the scroll model idle without an observed transition.
            defer {
                scrollingCaptureStart = nil
                captureWindowVisibility?.restoreIfFinished()
            }
            if !(await scroll.begin()), !Task.isCancelled, scroll.notice == .screenPermissionDenied {
                showMessage(.capture(.permissionDenied), .app)
            }
        }
    }

    private func toggleScrollingCapture() {
        let scroll = features.scroll
        switch scroll.state {
        case .collecting, .paused: scroll.stop()
        case .armed: scroll.start()
        case .selecting: scroll.cancel()
        default: perform(.scrollingCapture)
        }
    }

    private func chooseImageFile() {
        guard !isChoosingImageFile else { return }
        isChoosingImageFile = true
        Task {
            defer { isChoosingImageFile = false }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.png, .jpeg]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.message = String(localized: "Choose a PNG or JPEG image to open.")
            guard let url = await FilePanelPresenter.present(panel) else { return }
            importImage(from: .file(url))
        }
    }

    private func registerShortcutHandlers() {
        // Install handlers while disabled, then check macOS ownership before enabling any.
        KeyboardShortcuts.disable(ShortcutBinding.all.map(\.name))
        for binding in ShortcutBinding.all {
            let name = binding.name
            KeyboardShortcuts.onKeyUp(for: name) { [weak self] in
                self?.handleShortcut(binding)
            }
        }
        refreshShortcuts()
        observeShortcutReleases()
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshShortcuts() }
        }
        // Leaving Recortia is when a person goes to System Settings to free a held key.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchHeldShortcuts(restart: true) }
        }
    }

    /// KeyboardShortcuts releases its keys while a menu is open or a shortcut is being recorded, and
    /// drops any it cannot take back. Check on the next turn, after it has tried (ADR-005). The
    /// library does not publish its recording notification's name: the `shortcuts` E2E scenario
    /// fails if an update changes it.
    func observeShortcutReleases() {
        let recording = Notification.Name("KeyboardShortcuts_recorderActiveStatusDidChange")
        shortcutReleaseObservers = [NSMenu.didEndTrackingNotification, recording].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshShortcuts() }
            }
        }
    }

    func handleShortcut(_ binding: ShortcutBinding) {
        guard shortcutStatus.admitPress(named: binding.id) else { return }
        if let command = binding.command {
            perform(command)
        } else if binding.name == .scrollingToggle {
            toggleScrollingCapture()
        }
    }

    /// Retry unavailable keys until registration succeeds (ADR-005).
    func refreshShortcuts() {
        shortcutStatus.refreshAll()
        watchHeldShortcuts(restart: true)
    }

    /// Restore Defaults in Settings: the macOS-style table, every other command cleared.
    func restoreDefaultShortcuts() {
        shortcutStatus.reassign { ShortcutDefaults.restore() }
    }

    /// Quick at first (the user may be in System Settings freeing the key), then backing off to
    /// one check every 10 s, so a default install that keeps macOS's shortcuts wakes far less often
    /// (ADR-005). Activation, resigning active and opening shortcut settings restart quick checks.
    static func heldShortcutPollDelay(afterChecks checks: Int) -> Duration {
        .seconds(min(2 << min(max(checks, 0), 3), 10))
    }

    private func watchHeldShortcuts(restart: Bool = false) {
        guard shortcutStatus.needsRegistrationRetry else {
            heldShortcutWatch?.cancel()
            heldShortcutWatch = nil
            return
        }
        if restart {
            heldShortcutWatch?.cancel()
            heldShortcutWatch = nil
        }
        guard heldShortcutWatch == nil else { return }
        heldShortcutWatch = Task { [weak self] in
            var checks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heldShortcutPollDelay(afterChecks: checks))
                checks += 1
                guard let self, !Task.isCancelled else { return }
                self.shortcutStatus.retryUnavailable()
                if !self.shortcutStatus.needsRegistrationRetry {
                    self.heldShortcutWatch = nil
                    return
                }
            }
        }
    }
}

/// What quitting now would discard: editors whose edits were never exported, and a scrolling
/// capture waiting in its review.
struct QuitDiscards: Hashable {
    var editedImages: Int
    var scrollingReview: Bool

    var isEmpty: Bool { editedImages == 0 && !scrollingReview }
}
