import AppKit
import Domain
import Features
import Imaging
import SwiftUI

extension SettingsStore {
    /// A SwiftUI binding to one preference; writes go through `update`, which clamps and persists.
    func binding<Value>(_ keyPath: WritableKeyPath<Preferences, Value> & Sendable) -> Binding<Value> {
        Binding(
            get: { self.preferences[keyPath: keyPath] },
            set: { value in self.update { $0[keyPath: keyPath] = value } })
    }
}

extension Form {
    /// Reads what System Settings, Finder or another app can change: when the pane appears, and each time the
    /// person comes back to a window. `SourceRuleTests` keeps every pane on it. A `Section` gives what is
    /// attached to it to its rows, so only the whole form offers this.
    fileprivate func onEachVisit(perform read: @escaping () -> Void) -> some View {
        onAppear(perform: read)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in read() }
    }
}

// MARK: - General

struct GeneralSettingsTab: View {
    let settings: SettingsStore
    let loginItem: LoginItemModel?
    /// `AppModel.setShowsMenuBarIcon`, which explains the first hiding.
    let setShowsMenuBarIcon: @MainActor (Bool) -> Void
    /// Nil in previews; its toggle shows only in a build that can verify updates (FP-024).
    var updater: UpdaterModel? = nil

    var body: some View {
        Form {
            Section {
                if let loginItem {
                    Toggle(
                        "Open Recortia at login",
                        isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.setEnabled($0) }))
                    if loginItem.lastErrorOccurred {
                        Text(
                            "macOS did not change the login item. Check System Settings › General › Login Items & Extensions."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.loginItem.warning")
                    }
                } else {
                    Toggle("Open Recortia at login", isOn: .constant(false))
                        .disabled(true)
                    Text("Not available in this build.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Toggle(
                    "Keep running in the menu bar after the last window closes",
                    isOn: settings.binding(\.keepsRunningInMenuBar)
                )
                .accessibilityIdentifier("settings.keepRunningInMenuBar")
                Toggle(
                    "Show the icon in the menu bar",
                    isOn: Binding(get: { settings.preferences.showsMenuBarIcon }, set: setShowsMenuBarIcon)
                )
                .accessibilityIdentifier("settings.showsMenuBarIcon")
                Toggle(
                    "Always show in Dock",
                    isOn: Binding(
                        get: { settings.preferences.alwaysShowsInDock },
                        set: { value in
                            settings.update { $0.alwaysShowsInDock = value }
                            AppPresence.shared.alwaysShowsInDock = value
                        })
                )
                .accessibilityIdentifier("settings.alwaysShowsInDock")
                Picker(
                    "Appearance",
                    selection: Binding(
                        get: { settings.preferences.appAppearance },
                        set: { value in
                            settings.update { $0.appAppearance = value }
                            NSApp.appearance = AppModel.nsAppearance(for: value)
                        })
                ) {
                    Text("System").tag(AppAppearance.system)
                    Text("Light").tag(AppAppearance.light)
                    Text("Dark").tag(AppAppearance.dark)
                }
                .accessibilityIdentifier("settings.appearance")
                AppLanguagePickerRow()
                if let updater, updater.isOffered {
                    Toggle(
                        "Check for updates automatically",
                        isOn: Binding(
                            get: { updater.checksAutomatically }, set: { updater.setChecksAutomatically($0) })
                    )
                    .disabled(updater.status != .started)
                    .accessibilityIdentifier("settings.checksForUpdatesAutomatically")
                }
            }
            EditorZoomSettingsSection(settings: settings)
            PinsSettingsSection(settings: settings)
        }
        .onEachVisit { loginItem?.refresh() }
        .formStyle(.grouped)
    }
}

/// Lets the person override Recortia's macOS `AppleLanguages` entry (FR-14).
private struct AppLanguagePickerRow: View {
    @State private var selected: AppLanguagePreference = AppLanguagePreference.from(
        appleLanguages: UserDefaults.standard.stringArray(forKey: "AppleLanguages"))
    @State private var changedThisSession = false

    var body: some View {
        Picker("Language", selection: $selected) {
            Text("Automatic").tag(AppLanguagePreference.automatic)
            Text("English").tag(AppLanguagePreference.english)
            Text("Português (Brasil)").tag(AppLanguagePreference.portugueseBrazil)
        }
        .accessibilityIdentifier("settings.language")
        .onChange(of: selected) { _, next in
            if let value = next.appleLanguagesValue {
                UserDefaults.standard.set(value, forKey: "AppleLanguages")
            } else {
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            }
            changedThisSession = true
        }
        if changedThisSession {
            Text("Reopen Recortia to apply the new language.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings.language.relaunchNotice")
        }
    }
}

/// What a mouse wheel does over the editor canvas (FR-04).
struct EditorZoomSettingsSection: View {
    let settings: SettingsStore

    var body: some View {
        Section("Editor") {
            Toggle("Zoom with the scroll wheel", isOn: settings.binding(\.zoomsWithScrollWheel))
                .help(Text("Hold Option to scroll."))
                .accessibilityIdentifier("settings.zoomsWithScrollWheel")
            if settings.preferences.zoomsWithScrollWheel {
                Toggle("Reverse zoom direction", isOn: settings.binding(\.reversesScrollWheelZoom))
                    .accessibilityIdentifier("settings.reversesScrollWheelZoom")
            }
        }
    }
}

// MARK: - Shortcuts

struct ShortcutsSettingsTab: View {
    let status: ShortcutStatusModel
    let onRestoreDefaults: () -> Void

    var body: some View {
        Form {
            if status.isHoldingAny {
                Section {
                    MacOSShortcutsNotice()
                }
            }
            Section {
                ForEach(ShortcutBinding.all) { binding in
                    ShortcutRecorderRow(binding: binding, status: status)
                }
            }
            Section {
                Button("Restore Defaults", action: onRestoreDefaults)
            }
        }
        .formStyle(.grouped)
        .onAppear { status.noteUserAttention() }
    }
}

// MARK: - Capture

struct CaptureSettingsTab: View {
    let settings: SettingsStore
    let accessibility: (any AccessibilityPermissionService)?
    @State private var isTrusted = false

    var body: some View {
        Form {
            Section {
                Picker("After a capture", selection: settings.binding(\.afterCapture)) {
                    Text("Open the editor").tag(AfterCapture.openEditor)
                    Text("Show quick actions").tag(AfterCapture.showQuickActions)
                    Text("Pin the capture").tag(AfterCapture.pin)
                }
                .help(Text("Captures open in the editor while automatic masking is on."))
                .accessibilityIdentifier("settings.afterCapture")
                if settings.preferences.afterCapture == .showQuickActions {
                    Picker("Quick Actions auto-dismiss", selection: settings.binding(\.quickActionsTimeoutSeconds)) {
                        Text("5 seconds").tag(5)
                        Text("8 seconds").tag(8)
                        Text("15 seconds").tag(15)
                        Text("Never (manual)").tag(0)
                    }
                    .accessibilityIdentifier("settings.quickActionsTimeout")
                }
            }
            Section {
                Stepper(value: settings.binding(\.captureDelaySeconds), in: 0...CaptureRequest.maxDelaySeconds) {
                    Text("Delay: \(settings.preferences.captureDelaySeconds) s")
                }
                .help(
                    Text(
                        "Used by Capture with Delay. When set to 0, Capture with Delay waits \(CaptureCoordinator.fallbackDelaySeconds) seconds."
                    ))
            }
            Section {
                Toggle("Show the pointer in captures", isOn: settings.binding(\.captureShowsCursor))
                Toggle("Include window shadow", isOn: settings.binding(\.captureIncludesWindowShadow))
                WindowBackgroundSettings(settings: settings)
                Toggle("Play a sound after capture", isOn: settings.binding(\.playsCaptureSound))
                    .accessibilityIdentifier("settings.captureSound")
            }
            AccessibilitySettingsSections(
                settings: settings, accessibility: accessibility, isTrusted: isTrusted, refresh: refresh)
        }
        .onEachVisit(perform: refresh)
        .formStyle(.grouped)
    }

    private func refresh() {
        isTrusted = accessibility?.isTrusted ?? false
    }
}

/// What a new window capture is shown over (FR-02). The colour is composited when the image is
/// rendered, so the captured pixels and secure masks are unchanged.
struct WindowBackgroundSettings: View {
    let settings: SettingsStore
    private enum Kind: Hashable { case transparent, solid }

    var body: some View {
        let background = settings.preferences.windowCaptureBackground
        Picker(
            "Window background",
            selection: Binding(
                get: { background == .transparent ? Kind.transparent : .solid },
                set: { kind in
                    let isSolid = settings.preferences.windowCaptureBackground != .transparent
                    guard (kind == .solid) != isSolid else { return }
                    settings.update { $0.windowCaptureBackground = kind == .solid ? .solid(.white) : .transparent }
                })
        ) {
            Text("Transparent").tag(Kind.transparent)
            Text("Solid color").tag(Kind.solid)
        }
        .accessibilityIdentifier("settings.windowBackground")
        if case .solid(let color) = background {
            ColorPicker(
                "Background color",
                selection: Binding(
                    get: { color.cgColor },
                    set: { picked in
                        guard let rgba = RGBA(cgColor: picked) else { return }
                        settings.update { $0.windowCaptureBackground = .solid(rgba) }
                    }),
                supportsOpacity: false
            )
            .accessibilityIdentifier("settings.windowBackgroundColor")
        }
    }
}

// MARK: - Export

struct ExportSettingsTab: View {
    let settings: SettingsStore
    let folders: (any SaveFolderService)?
    var chooseFolder: () -> URL? = { nil }
    var report: (UserMessage) -> Void = { _ in }
    var chooseLibraryFolder: () -> URL? = { nil }
    /// The folder's reachability lives in the file system, which SwiftUI does not observe, so it
    /// is resolved when this pane appears, when the remembered folder changes, and whenever one
    /// of this app's windows becomes key (the person may have moved or deleted it meanwhile).
    @State private var folderStatus: AutomaticSaveFolder?

    /// The stored format, shown as PNG on a Mac that cannot encode HEIC; only a pick writes it.
    private var format: Binding<ExportFormatKind> {
        let stored = settings.binding(\.exportFormat)
        let encodesHEIC = settings.encodesHEIC
        return Binding(
            get: { stored.wrappedValue == .heic && !encodesHEIC ? .png : stored.wrappedValue },
            set: { stored.wrappedValue = $0 })
    }

    var body: some View {
        Form {
            Section {
                Picker("Format", selection: format) {
                    Text("PNG").tag(ExportFormatKind.png)
                    Text("JPEG").tag(ExportFormatKind.jpeg)
                    if settings.encodesHEIC {
                        Text("HEIC").tag(ExportFormatKind.heic)
                    }
                    Text("Automatic (PNG or JPEG)").tag(ExportFormatKind.automatic)
                }
                .help(Text("Copy Image always places a PNG on the clipboard."))
                .accessibilityIdentifier("settings.exportFormat")
                if format.wrappedValue == .jpeg || format.wrappedValue == .heic {
                    Slider(value: settings.binding(\.jpegQuality), in: 0.1...1, step: 0.05) {
                        format.wrappedValue == .heic ? Text("HEIC quality") : Text("JPEG quality")
                    } minimumValueLabel: {
                        Text("Smaller")
                    } maximumValueLabel: {
                        Text("Better")
                    }
                    .accessibilityValue(
                        Text(settings.preferences.jpegQuality, format: .percent.precision(.fractionLength(0))))
                }
                Picker("Scale", selection: settings.binding(\.defaultExportScale)) {
                    Text(0.5, format: .percent).tag(0.5)
                    Text(1.0, format: .percent).tag(1.0)
                    Text(2.0, format: .percent).tag(2.0)
                }
                Toggle(
                    "Downscale Retina captures to 1×",
                    isOn: settings.binding(\.downscalesRetinaExports)
                )
                .help(Text("Halves 2× Retina captures when exporting at 100%."))
                .accessibilityIdentifier("settings.downscalesRetinaExports")
            }
            FilenameTemplateSection(settings: settings)
            Section {
                if settings.loadIssue == .unverifiedConsent {
                    Label(
                        "Automatic copy, save, and scrolling, GitHub upload, the Library, element snapping, update checks, and diagnostics were turned off, and the save and Library folders were cleared, because their saved settings could not be verified. Turn them on again if you want them.",
                        systemImage: "exclamationmark.shield"
                    )
                    .font(.callout)
                }
                Toggle("Copy automatically after capture", isOn: settings.binding(\.autoCopy))
                Toggle(
                    "Save automatically after capture",
                    isOn: Binding(get: { settings.preferences.autoSave }, set: setAutomaticSave)
                )
                .disabled(folders == nil)
                .accessibilityIdentifier("settings.autoSave")
                LabeledContent("Save folder") {
                    HStack(spacing: DesignTokens.Space.s) {
                        // A folder name is user data: truncate it and keep the whole value in a
                        // tooltip, so a long or localized name cannot wrap the row and push the
                        // control off its trailing edge.
                        Text(folderDescription)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folderDescription)
                            .accessibilityIdentifier("settings.saveFolder.name")
                        Button("Choose…", action: replaceFolder)
                            .disabled(folders == nil)
                            .accessibilityIdentifier("settings.saveFolder.choose")
                        if settings.preferences.preferredSaveFolderBookmark != nil {
                            Button("Remove", action: settings.clearAutomaticSaveFolder)
                                .accessibilityIdentifier("settings.saveFolder.remove")
                        }
                    }
                }
                if settings.preferences.autoSave, folderStatus == .unavailable {
                    Label(
                        "The save folder is unavailable, so automatic saves fail. Choose another folder.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout)
                    .accessibilityIdentifier("settings.saveFolder.unavailable")
                }
            } header: {
                Text("Automatic export")
            } footer: {
                // FR-07's mandatory disclosure, the only footer left in Settings.
                Text("Runs right after a capture, before you edit or redact, and cannot be taken back from other apps.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            LocalLibrarySettingsSection(settings: settings, chooseFolder: chooseLibraryFolder, report: report)
        }
        .onEachVisit(perform: refreshFolderStatus)
        .formStyle(.grouped)
        .onChange(of: settings.preferences.preferredSaveFolderBookmark, refreshFolderStatus)
    }

    private func refreshFolderStatus() {
        folderStatus = folders.map { settings.automaticSaveFolder(resolvingWith: $0) }
    }

    private var folderDescription: String {
        switch folderStatus {
        case .available(let url): FileManager.default.displayName(atPath: url.path)
        case .unavailable: String(localized: "Unavailable")
        case .notChosen?: String(localized: "None")
        case nil:
            settings.preferences.preferredSaveFolderBookmark == nil
                ? String(localized: "None") : String(localized: "Chosen")
        }
    }

    private func setAutomaticSave(_ enabled: Bool) {
        guard let folders else { return }
        rememberingFolder { try settings.setAutomaticSave(enabled, folders: folders, chooseFolder: chooseFolder) }
    }

    private func replaceFolder() {
        rememberingFolder { try settings.chooseAutomaticSaveFolder(chooseFolder) }
    }

    /// A folder whose access cannot be remembered leaves the settings unchanged and says so.
    private func rememberingFolder(_ change: () throws -> Void) {
        do {
            try change()
        } catch {
            report(.folderBookmarkFailed)
        }
    }
}

/// Opt-in sanitized local capture library preferences (ADR-015).
private struct LocalLibrarySettingsSection: View {
    let settings: SettingsStore
    var chooseFolder: () -> URL?
    var report: (UserMessage) -> Void = { _ in }

    var body: some View {
        Section {
            Toggle(
                "Keep sanitized captures in local library",
                isOn: Binding(
                    get: { settings.preferences.keepsLocalLibrary },
                    set: { enabled in
                        if enabled, settings.preferences.libraryFolderBookmark == nil {
                            chooseLibraryFolder()
                        } else {
                            settings.update { $0.keepsLocalLibrary = enabled }
                        }
                    })
            )
            .accessibilityIdentifier("settings.keepsLocalLibrary")
            Toggle(
                "Organize library by application",
                isOn: settings.binding(\.libraryOrganizesByApp)
            )
            .disabled(!settings.preferences.keepsLocalLibrary)
            .accessibilityIdentifier("settings.libraryOrganizesByApp")
            LabeledContent("Library folder") {
                HStack(spacing: DesignTokens.Space.s) {
                    Text(libraryFolderLabel)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("settings.libraryFolder.name")
                    Button("Choose…", action: chooseLibraryFolder)
                        .accessibilityIdentifier("settings.libraryFolder.choose")
                    if settings.preferences.libraryFolderBookmark != nil {
                        Button("Remove") {
                            settings.update {
                                $0.libraryFolderBookmark = nil
                                $0.keepsLocalLibrary = false
                            }
                        }
                        .accessibilityIdentifier("settings.libraryFolder.remove")
                    }
                }
            }
        } header: {
            Text("Local library (optional)")
        } footer: {
            Text(
                "Stores only flattened, sanitized PNGs in your chosen folder. Never keeps unredacted originals or window titles."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var libraryFolderLabel: String {
        guard let bookmark = settings.preferences.libraryFolderBookmark else {
            return String(localized: "Not chosen")
        }
        var stale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return String(localized: "Unavailable") }
        return url.lastPathComponent
    }

    private func chooseLibraryFolder() {
        guard let folder = chooseFolder() else { return }
        guard
            let bookmark = try? folder.bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        else {
            report(.folderBookmarkFailed)
            return
        }
        settings.update {
            $0.libraryFolderBookmark = bookmark
            $0.keepsLocalLibrary = true
        }
    }
}

@MainActor
enum SaveFolderPanel {
    static func choose() -> URL? {
        chooseFolder(message: String(localized: "Choose where automatic saves go."))
    }

    static func chooseFolder(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = message
        return FilePanelPresenter.runModal(panel)
    }
}

@MainActor
enum LibraryFolderPanel {
    static func choose() -> URL? {
        SaveFolderPanel.chooseFolder(message: String(localized: "Choose where local library captures are stored."))
    }
}

// MARK: - Privacy

struct PrivacySettingsTab: View {
    let settings: SettingsStore
    /// Nil in previews, which have no diagnostics file.
    let diagnostics: DiagnosticsRecorder?
    @State private var hasDiagnosticsFile = false

    var body: some View {
        Form {
            Section("What stays on this Mac") {
                Text(
                    "Recortia keeps no copies of your captures unless you turn on the Library, which saves them in a folder you choose. Optional GitHub upload sends still captures only after separate setup and consent."
                )
                Text(
                    "Recortia saves only these settings. It writes an image to disk or the clipboard only when you choose Copy, Save, drag an image out, or turn on automatic export."
                )
            }
            Section("Redaction") {
                Toggle(
                    "Mask e-mail addresses and phone numbers in new captures and opened images",
                    isOn: Binding(
                        get: { settings.autoRedactsSensitiveTextEffective },
                        set: { settings.setAutoRedactsSensitiveText($0) }
                    )
                )
                .accessibilityIdentifier("settings.autoRedactsSensitiveText")
                Text(
                    "Solid redaction replaces the covered pixels with an opaque color in the exported image. It is the secure tool."
                )
                Text(
                    "Blur and pixelation are cosmetic. They can leave text recoverable, so do not use them to hide secrets."
                )
                Text(
                    "Redaction applies to the image you export from Recortia. It cannot find every secret, and it cannot remove copies you exported or shared earlier."
                )
            }
            Section("Permissions") {
                Text(
                    "Screen Recording is requested the first time you capture. Accessibility is requested only if you turn on snapping to interface elements or automatic scrolling."
                )
            }
            if let diagnostics {
                DiagnosticsSettingsSection(
                    settings: settings, diagnostics: diagnostics, fileExists: hasDiagnosticsFile, refresh: refresh)
            }
        }
        .onEachVisit(perform: refresh)
        .formStyle(.grouped)
    }

    private func refresh() {
        guard let diagnostics else { return }
        Task { hasDiagnosticsFile = await diagnostics.fileExists() }
    }
}

/// The optional diagnostics file (B-10). Show in Finder and Delete need the file; whether it
/// exists is read from the writer on appearance, after each action here and whenever a window of
/// this app becomes key.
struct DiagnosticsSettingsSection: View {
    let settings: SettingsStore
    let diagnostics: DiagnosticsRecorder
    let fileExists: Bool
    let refresh: () -> Void

    var body: some View {
        Section("Diagnostics") {
            Toggle(
                "Write a diagnostics file",
                isOn: Binding(
                    get: { settings.preferences.writesDiagnosticsFile },
                    set: { on in
                        diagnostics.setOn(on)
                        refresh()
                    })
            )
            .accessibilityIdentifier("settings.diagnostics")
            Text(
                "Only event names, counts and durations, never images, text or file names. Recortia never sends it; attach it to a report yourself."
            )
            HStack {
                Button("Show in Finder") {
                    Task {
                        let files = await diagnostics.existingFiles()
                        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
                    }
                }
                .accessibilityIdentifier("settings.diagnostics.show")
                Button("Delete", role: .destructive) {
                    Task {
                        await diagnostics.delete()
                        refresh()
                    }
                }
                .accessibilityIdentifier("settings.diagnostics.delete")
            }
            .disabled(!fileExists)
        }
    }
}

// MARK: - OCR

struct OCRSettingsTab: View {
    let settings: SettingsStore
    let languages: OCRLanguagesModel?

    var body: some View {
        Form {
            Section {
                Picker("Copied text", selection: settings.binding(\.ocrTextMode)) {
                    Text("Keep line breaks").tag(OCRTextMode.preserveLineBreaks)
                    Text("Join into one line").tag(OCRTextMode.normalizedWhitespace)
                    Text("Exactly as recognized").tag(OCRTextMode.raw)
                }
                if case .loaded(let list) = languages?.state {
                    Picker("Primary language", selection: settings.binding(\.primaryRecognitionLanguage)) {
                        Text("Automatic").tag(String?.none)
                        ForEach(list, id: \.maximalIdentifier) { language in
                            Text(Self.name(of: language)).tag(String?.some(language.maximalIdentifier))
                        }
                    }
                    .accessibilityIdentifier("settings.primaryRecognitionLanguage")
                }
            }
            Section("Available languages") {
                languageList
            }
        }
        .formStyle(.grouped)
        .task {
            await languages?.load()
            if case .loaded(let list) = languages?.state {
                settings.forgetUnsupportedPrimaryRecognitionLanguage(supported: list)
            }
        }
    }

    static func name(of language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.maximalIdentifier)
            // Vision reports some identifiers (such as "vi-VT") that name no region.
            ?? language.languageCode.flatMap { Locale.current.localizedString(forLanguageCode: $0.identifier) }
            ?? language.minimalIdentifier
    }

    @ViewBuilder
    private var languageList: some View {
        switch languages?.state {
        case .loaded(let list):
            ForEach(list, id: \.maximalIdentifier) { language in
                Text(Self.name(of: language))
            }
        case .loading, .notLoaded:
            ProgressView()
                .accessibilityLabel(Text("Loading languages"))
        case .unavailable, nil:
            Text("Language information is not available.")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Pins (a section of General)

/// How saved files are named (FR-07, A-9). Each edit is admitted once by
/// `FilenameTemplate(validating:)`: an accepted template is stored, a refused one stores nothing
/// and files keep the default name while the field says why.
struct FilenameTemplateSection: View {
    let settings: SettingsStore
    @State private var draft: String?
    @State private var refusal: FilenameTemplateError?

    var body: some View {
        Section {
            TextField(
                "Name of saved files",
                text: Binding(get: { draft ?? settings.preferences.filenameTemplate.text }, set: admit)
            )
            .help(Text("Placeholders: {date}, {time}, {counter}"))
            .accessibilityIdentifier("settings.filenameTemplate")
            if let refusal {
                Label {
                    Text("\(Self.reason(refusal)) Saved files keep the default name.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.callout)
                .accessibilityIdentifier("settings.filenameTemplate.message")
            } else {
                Group {
                    // Automatic decides after encoding: a JPEG only when it is much smaller (FR-07).
                    if settings.preferences.exportFormat == .automatic {
                        Text("Example: \(example), or .jpg when a JPEG is much smaller")
                    } else {
                        Text("Example: \(example)")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .accessibilityIdentifier("settings.filenameTemplate.example")
            }
        }
    }

    private var example: String {
        let options = settings.exportOptions
        return options.filenameTemplate.name(for: Date(), format: options.format).name(attempt: 1)
    }

    private func admit(_ text: String) {
        draft = text
        do throws(FilenameTemplateError) {
            let template = try FilenameTemplate(validating: text)
            refusal = nil
            settings.update { $0.filenameTemplate = template }
        } catch {
            refusal = error
            settings.update { $0.filenameTemplateChoice = nil }
        }
    }

    static func reason(_ refusal: FilenameTemplateError) -> String {
        switch refusal {
        case .empty: String(localized: "Enter a file name.")
        case .tooLong: String(localized: "The name is too long.")
        case .misplacedPeriod:
            String(localized: "A file name cannot start or end with a period, or have two periods in a row.")
        case .unsupportedCharacter:
            String(localized: "Use only letters, numbers, spaces, hyphens, underscores, periods and parentheses.")
        case .unknownPlaceholder: String(localized: "Use only the placeholders {date}, {time} and {counter}.")
        }
    }
}

struct PinsSettingsSection: View {
    let settings: SettingsStore

    var body: some View {
        Section("Pins") {
            Slider(value: settings.binding(\.pinDefaultOpacity), in: SettingsStore.opacityRange, step: 0.05) {
                Text("Default opacity")
            } minimumValueLabel: {
                Text(SettingsStore.opacityRange.lowerBound, format: .percent)
            } maximumValueLabel: {
                Text(SettingsStore.opacityRange.upperBound, format: .percent)
            }
            .accessibilityValue(
                Text(settings.preferences.pinDefaultOpacity, format: .percent.precision(.fractionLength(0)))
            )
            .accessibilityIdentifier("settings.pinOpacity")
        }
    }
}

// MARK: - Accessibility features (sections of Capture)

/// The two Capture options that use Accessibility, element snapping (ADR-010) and automatic
/// scrolling (ADR-002), with the one permission status they share. Turning either on is the only
/// place Recortia asks for Accessibility.
struct AccessibilitySettingsSections: View {
    let settings: SettingsStore
    let accessibility: (any AccessibilityPermissionService)?
    /// What the pane read last, and how it reads again.
    let isTrusted: Bool
    let refresh: () -> Void

    var body: some View {
        Section {
            Toggle("Snap to interface elements", isOn: binding(\.snapsToInterfaceElements))
                .disabled(accessibility == nil)
                .accessibilityIdentifier("settings.snapsToInterfaceElements")
            Text("Reads only the position and size of buttons and other elements under the pointer, never their text.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        Section("Scrolling Capture") {
            Toggle("Scroll automatically", isOn: binding(\.automaticScrollingEnabled))
                .disabled(accessibility == nil)
                .help(
                    Text(
                        "Automatic scrolling needs Accessibility permission so Recortia can scroll the area you chose. It sends only scroll actions to that area, never keystrokes or clicks. Manual scrolling always works without it."
                    )
                )
                .accessibilityIdentifier("settings.automaticScrolling")
        }
        Section {
            LabeledContent("Accessibility") {
                Group {
                    if accessibility == nil {
                        Text("Not available in this build.")
                    } else {
                        Text(isTrusted ? "Allowed" : "Not allowed")
                    }
                }
                .accessibilityIdentifier("settings.accessibilityStatus")
            }
            if accessibility != nil {
                Button("Check Again", action: refresh)
                    .accessibilityIdentifier("settings.accessibilityCheckAgain")
            }
        }
    }

    /// Turning the option on without Accessibility shows the system prompt once; turning it off
    /// asks nothing.
    private func binding(_ option: WritableKeyPath<Preferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings.preferences[keyPath: option] },
            set: { enabled in
                settings.update { $0[keyPath: option] = enabled }
                if enabled, let accessibility, !accessibility.isTrusted {
                    accessibility.requestWithPrompt()
                }
                refresh()
            })
    }
}

#if DEBUG
    #Preview("Settings") {
        SettingsPreview()
    }

    /// The production tab controller, as the Settings window shows it.
    private struct SettingsPreview: NSViewControllerRepresentable {
        func makeNSViewController(context: Context) -> NSTabViewController {
            SettingsWindowController.makeTabs(model: PreviewSupport.appModel())
        }
        func updateNSViewController(_ controller: NSTabViewController, context: Context) {}
    }

    #Preview("General with login item") {
        GeneralSettingsTab(
            settings: PreviewSupport.settings(), loginItem: PreviewSupport.loginItem(), setShowsMenuBarIcon: { _ in }
        )
        .frame(width: 560)
    }

    #Preview("Export") {
        let settings = PreviewSupport.settings()
        settings.update { $0.defaultExportFormat = .jpeg }
        return ExportSettingsTab(settings: settings, folders: nil)
            .frame(width: 560, height: 520)
    }

    #Preview("Text Recognition") {
        OCRSettingsTab(settings: PreviewSupport.settings(), languages: PreviewSupport.ocrLanguages())
            .frame(width: 560, height: 400)
    }

    #Preview("Privacy") {
        PrivacySettingsTab(settings: PreviewSupport.settings(), diagnostics: nil)
            .frame(width: 560, height: 520)
    }

    #Preview("Capture") {
        CaptureSettingsTab(settings: PreviewSupport.settings(), accessibility: nil)
            .frame(width: 560)
    }
#endif
