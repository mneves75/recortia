#if DEBUG
    /// Every scenario, in run order. Ids are stable: they name screenshots and `-RecortiaE2EOnly`.
    @MainActor
    enum E2EScenarios {
        static let all: [E2EScenario] = [
            E2EScenario(id: "onboarding", title: "First-launch onboarding", run: ShellScenarios.onboarding),
            E2EScenario(id: "menu", title: "Menu bar menu", run: ShellScenarios.menu),
            E2EScenario(
                id: "space-policy", title: "Every window follows the active Space", run: SpaceScenarios.spacePolicy),
            E2EScenario(
                id: "window-presence", title: "Recortia joins ⌘Tab and the Dock while a window is open",
                run: PresenceScenarios.windowPresence),
            E2EScenario(
                id: "launch-presentation", title: "Opening Recortia shows a window; Open at login does not",
                run: PresenceScenarios.launchPresentation),
            E2EScenario(
                id: "last-window", title: "Closing the last window quits only when the person chose that",
                run: LastWindowScenarios.quitAfterLastWindow),
            E2EScenario(
                id: "other-spaces", title: "Capture leaves windows on other Spaces alone",
                run: DesktopScenarios.otherSpaces),
            E2EScenario(
                id: "screen-choice", title: "Windows open on the captured or pointer display",
                run: DesktopScenarios.screenChoice),
            E2EScenario(
                id: "overlay-walk", title: "The capture overlay captures what it shows, whatever the order of events",
                run: OverlayWalkScenarios.walk),
            E2EScenario(
                id: "countdown-cancel", title: "Countdown cancels by click and keyboard",
                run: DesktopScenarios.countdownCancel),
            E2EScenario(
                id: "held-shortcut-polling", title: "Held shortcuts are re-checked with backoff",
                run: DesktopScenarios.heldShortcutPolling),
            E2EScenario(
                id: "capture-menu-focus", title: "Dismissing the capture menu returns focus",
                run: DesktopScenarios.captureMenuFocus),
            E2EScenario(id: "settings", title: "Settings tabs", run: ShellScenarios.settings),
            E2EScenario(
                id: "updater", title: "Check for Updates reports each result without network",
                run: UpdaterScenarios.updater),
            E2EScenario(
                id: "quit-confirmation", title: "Quit asks before discarding edits",
                run: ShellScenarios.quitConfirmation),
            E2EScenario(id: "shortcuts", title: "macOS-style default shortcuts", run: ShortcutScenarios.defaults),
            E2EScenario(id: "capture-menu", title: "Capture menu (⇧⌘5)", run: ShortcutScenarios.captureMenu),
            E2EScenario(id: "region-overlay", title: "Region selection overlay", run: CaptureScenarios.regionOverlay),
            E2EScenario(
                id: "capture-focus", title: "Shortcut selection preserves the current application and Space",
                run: CaptureVisibilityScenarios.shortcutFocus),
            E2EScenario(
                id: "capture-focus-repeat", title: "Repeated shortcut overlays own the keyboard",
                run: CaptureVisibilityScenarios.repeatedShortcutFocus, runsOnlyWhenNamed: true),
            E2EScenario(id: "space-window", title: "Space switches to a window", run: ShortcutScenarios.spaceForWindow),
            E2EScenario(
                id: "capture-precision", title: "Region selection nudges, keeps a ratio and snaps to windows",
                run: CapturePrecisionScenarios.precision),
            E2EScenario(
                id: "element-snapping", title: "Region selection snaps to interface elements when allowed",
                run: ElementSnappingScenarios.snapping),
            E2EScenario(id: "window-chooser", title: "Window chooser", run: CaptureScenarios.windowChooser),
            E2EScenario(id: "countdown", title: "Delayed capture countdown", run: CaptureScenarios.countdown),
            E2EScenario(id: "capture-editor", title: "Capture to editor", run: CaptureScenarios.captureToEditor),
            E2EScenario(
                id: "editor-presentation", title: "Capture completion presents the real editor",
                run: CaptureVisibilityScenarios.editorPresentation),
            E2EScenario(
                id: "editor-window-size", title: "Editors open at one consistent size",
                run: EditorWindowSizeScenarios.consistentSize),
            E2EScenario(
                id: "editor-release", title: "A closed editor is let go",
                run: EditorWindowSizeScenarios.release),
            E2EScenario(
                id: "editor-zoom", title: "Wheel zoom acts on mouse wheels only",
                run: EditorZoomScenarios.zoom),
            E2EScenario(
                id: "recapture", title: "Hide existing windows during recapture",
                run: CaptureVisibilityScenarios.recapture),
            E2EScenario(
                id: "capture-admission", title: "One capture session across modes",
                run: CaptureVisibilityScenarios.admission),
            E2EScenario(
                id: "editor-toolbar", title: "Tools and actions live in the window toolbar",
                run: EditorToolbarScenarios.toolbar),
            E2EScenario(
                id: "editor-menu", title: "Every editor command is in the menu bar",
                run: EditorMenuScenarios.commands),
            E2EScenario(
                id: "menus-let-go", title: "An opened menu keeps nothing of a closed window",
                run: EditorMenuScenarios.letGo),
            E2EScenario(
                id: "reopen-closed", title: "A closed editor's image can be reopened for 10 minutes",
                run: ReopenClosedScenarios.reopenClosed),
            E2EScenario(id: "annotations", title: "Editor annotations and undo", run: EditorScenarios.annotations),
            E2EScenario(id: "curved-arrows", title: "Editable curved arrows", run: CurvedArrowScenarios.editing),
            E2EScenario(
                id: "arrow-styles", title: "Arrowhead styles and smoothed strokes", run: ArrowStyleScenarios.styles),
            E2EScenario(
                id: "saved-colors", title: "Explicit saved annotation colors", run: EditorScenarios.savedColors),
            E2EScenario(
                id: "text-font-designs", title: "Native editable text font designs",
                run: TextAppearanceScenarios.fontDesigns),
            E2EScenario(
                id: "text-layout-failure", title: "Text render failure clears partial canvas output",
                run: TextAppearanceScenarios.layoutFailure),
            E2EScenario(
                id: "text-decorations", title: "Native outlined and boxed text",
                run: TextDecorationScenarios.decorations),
            E2EScenario(
                id: "canvas-focus", title: "Space pan ends when keyboard ownership changes",
                run: EditorScenarios.canvasFocus),
            E2EScenario(
                id: "inspector-context", title: "The inspector shows what the person is working on",
                run: InspectorScenarios.contextual),
            E2EScenario(
                id: "inspector-height", title: "Resize an image by its inspector height",
                run: EditorScenarios.inspectorHeight),
            E2EScenario(id: "redaction", title: "Redaction and RED-01", run: EditorScenarios.redaction),
            E2EScenario(id: "crop-resize", title: "Crop and resize", run: EditorScenarios.cropResize),
            E2EScenario(
                id: "layer-transforms", title: "Rotate, flip and duplicate keep masks and exports aligned",
                run: LayerTransformScenarios.layerTransforms),
            E2EScenario(id: "ocr-qr", title: "Text recognition and QR", run: RecognitionScenarios.ocrAndQR),
            E2EScenario(id: "pixel-tools", title: "Loupe, ruler, and color picker", run: EditorScenarios.pixelTools),
            E2EScenario(
                id: "colour-tools", title: "Colour copy formats, darkest-pixel sampling and contrast",
                run: ColourToolsScenarios.colourTools),
            E2EScenario(id: "composition", title: "Composition and presentation", run: EditorScenarios.composition),
            E2EScenario(
                id: "framing-presets", title: "Framing presets, balance, swatches and the saved default framing",
                run: FramingScenarios.framingPresets),
            E2EScenario(id: "export-sinks", title: "Copy, save, and drag out", run: OutputScenarios.exportSinks),
            E2EScenario(
                id: "heic-and-print", title: "Save as HEIC and print the sanitized image",
                run: HEICPrintScenarios.heicAndPrint),
            E2EScenario(
                id: "automatic-export", title: "Automatic export cancellation, busy notice and GitHub",
                run: AutomaticExportScenarios.regression),
            E2EScenario(
                id: "export-feedback-routing", title: "Automatic-export failures are never hidden",
                run: AutomaticExportScenarios.feedbackRouting),
            E2EScenario(
                id: "automatic-outcomes", title: "What the settings ask of a capture happens, or is told",
                run: AutomaticOutcomeScenarios.everyOutcome),
            E2EScenario(
                id: "message-room", title: "Every message and enlarged capture has its room",
                run: AutomaticOutcomeScenarios.messageRoom),
            E2EScenario(
                id: "automatic-save-settings", title: "Automatic save writes only to the folder chosen in Settings",
                run: AutomaticSaveScenarios.settings),
            E2EScenario(
                id: "diagnostics", title: "The diagnostics file holds only typed events, and only while it is on",
                run: DiagnosticsScenarios.file),
            E2EScenario(
                id: "auto-redaction", title: "New captures are masked before they are shown or exported",
                run: AutoRedactionScenarios.autoRedaction),
            E2EScenario(
                id: "auto-redaction-sources",
                title: "Scrolling captures and opened images are masked before they are shown",
                run: AutoRedactionScenarios.sources),
            E2EScenario(
                id: "text-redaction", title: "Text-only redaction covers each recognized line, never less",
                run: TextRedactionScenarios.textRedaction),
            E2EScenario(id: "pins", title: "Pins", run: OutputScenarios.pins),
            E2EScenario(
                id: "pin-on-top", title: "Pins float and let clicks through only when asked, and unlock together",
                run: PinLayeringScenarios.pinOnTop),
            E2EScenario(
                id: "quick-actions", title: "Quick actions after a capture hold it only until dismissed",
                run: QuickActionsScenarios.quickActions),
            E2EScenario(
                id: "appearance-contrast", title: "Review marks stay visible on dark and light content",
                run: AppearanceScenarios.reviewContrast),
            E2EScenario(
                id: "window-latency", title: "Each window opens in under 50 ms", run: LatencyScenarios.windowLatency,
                runsOnlyWhenNamed: true),
            E2EScenario(
                id: "latency-prebuilt", title: "Pre-built capture windows: measured, and invisible while spare",
                run: PrebuiltWindowScenarios.latency),
            E2EScenario(id: "scrolling", title: "Scrolling capture", run: ScrollScenarios.scrolling),
            E2EScenario(
                id: "scroll-horizontal", title: "Scrolling capture of a page that scrolls to the right",
                run: ScrollScenarios.horizontal),
            E2EScenario(
                id: "scroll-target-binding", title: "Automatic scrolling stays bound through discovery and Stop",
                run: ScrollScenarios.automaticTarget),
            E2EScenario(id: "import", title: "Import and import errors", run: OutputScenarios.importFiles),
            E2EScenario(
                id: "import-admission", title: "One import read/decode across documents and layers",
                run: OutputScenarios.importAdmission),
            E2EScenario(
                id: "editor-notices", title: "Editor notices are announced and failures stay until dismissed",
                run: EditorFixScenarios.notices),
            E2EScenario(
                id: "github-destination", title: "Changing the destination removes the old token",
                run: EditorFixScenarios.githubDestination),
            E2EScenario(
                id: "stale-folder", title: "A stale save-folder bookmark still resolves and is renewed",
                run: EditorFixScenarios.staleFolderBookmark),
            E2EScenario(
                id: "canvas-drop", title: "A canvas drop survives the drag pasteboard clearing",
                run: EditorFixScenarios.dropOutlivesPasteboard),
            E2EScenario(
                id: "window-release", title: "Closed editors, panels, Settings, and Onboarding release their memory",
                run: WindowReleaseScenarios.windowRelease),
            E2EScenario(
                id: "library", title: "Local library toolbar, Light/Dark chrome, search and Undo Trash",
                run: LibraryScenarios.library),
        ]
    }
#endif
