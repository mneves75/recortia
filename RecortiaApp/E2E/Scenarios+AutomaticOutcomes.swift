#if DEBUG
    import AppKit
    import Domain
    import Features
    import MacPlatform

    /// What the settings ask of a capture happens, or the person hears why not: for every place a capture
    /// can go, every output that is made by itself, and every way the work can end.
    @MainActor
    enum AutomaticOutcomeScenarios {
        private enum Place: CaseIterable { case editor, maskedEditor, thumbnail, pin }
        private enum Output: CaseIterable { case copy, save, library, upload }
        private enum Ending: Hashable {
            case well
            case cannot(Output)
            /// The Mac locks once the upload was confirmed and before the app heard of it.
            case locked
            /// The person closes what shows the capture: an editor at that same moment, a thumbnail
            /// while its copy for the Library still waits.
            case closed
        }

        static func everyOutcome(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let before = harness.settings.preferences
            let work = harness.output.workDirectory.appending(path: "automatic-outcomes", directoryHint: .isDirectory)
            harness.sensitiveText.regions = [AutoRedactionScenarios.secretPixels]
            defer { harness.settings.update { $0 = before } }
            for place in Place.allCases {
                for ending in [.well, .cannot(.save), .cannot(.library), .cannot(.upload), .locked, .closed] as [Ending]
                where place != .pin || ending != .closed {
                    let folder = work.appending(path: "\(place)-\(context.assertions.count)")
                    let faults = try await faults(of: place, ending: ending, in: folder, harness, context)
                    context.check(
                        "\(place), \(ending): each output is made or its failure told", faults.isEmpty, "\(faults)")
                    harness.editors.closeAll()
                    harness.features.quickActions.dismiss()
                    harness.features.pins.closeAll()
                }
            }
        }

        /// Every message about an export has its room in the smallest editor. The thumbnail has room for its
        /// message, and the display for the enlarged capture, whatever the shape of the capture is.
        static func messageRoom(_ harness: E2EHarness, _ context: ScenarioContext) async throws {
            let editor = try await harness.openImported(harness.desktop, name: "message-room.png")
            let (window, root) = (
                try context.unwrap("an editor window", editor.window),
                try context.unwrap("its content", editor.contentRoot)
            )
            let link = try context.unwrap("a link", URL(string: "https://github.com/fixture/private/blob/main/a.png"))
            let others: [ExportFailure] = [
                .upload(.completionUnknown), .upload(.publicRepository), .leftover(name: "a.tmp"),
            ]
            let outcomes = (AutomaticExportScenarios.failures + others).map(ExportOutcome.failed) + [.uploaded(link)]
            for size in [window.contentMinSize, NSSize(width: 1100, height: 720), E2ESnapshot.editorSize] {
                window.setContentSize(size)
                for outcome in outcomes {
                    editor.model.reportAutomaticExport(outcome)
                    await E2ESnapshot.settle(root)
                    let faults = E2ELayoutAudit.faults(in: ScenarioContext.rendered(root))
                    context.check("\(size.width): room for \(outcome)", faults.isEmpty, "\(faults)")
                    editor.model.dismissNotice()
                }
            }
            editor.model.reportAutomaticExport(.failed(.upload(.publicRepository)))
            await E2EActions.snapshotEditor(editor, context, shot: "editor")

            harness.settings.update { $0.afterCapture = .pin }
            defer { harness.settings.update { $0.afterCapture = .openEditor } }
            for _ in 0..<PinLimits.maxPins { await editor.model.pin() }
            let model = harness.features.quickActions
            let ui = harness.quickActionsUI
            for area in [
                CGRect(x: 40, y: 40, width: 900, height: 12), CGRect(x: 40, y: 40, width: 12, height: 500),
                CGRect(x: 40, y: 40, width: 400, height: 300), CGRect(origin: .zero, size: SyntheticDesktop.size),
            ] {
                let shape = "\(Int(area.width))x\(Int(area.height))"
                harness.app.perform(.captureRegion)
                try context.require(
                    "\(shape) is captured",
                    harness.features.capture.commitRegionNow(
                        E2EActions.desktopRect(area), on: harness.capture.display))
                try context.require(
                    "a pin too many becomes a thumbnail", await E2EWait.until { ui.panel?.isVisible == true })
                let thumbnail = try context.unwrap("the thumbnail", ui.panel?.contentView)
                context.check("it says why", model.capture?.automaticPinFailure == .limitReached)
                await E2ESnapshot.settle(thumbnail)
                context.snapshot(thumbnail, shot: "thumbnail-\(shape)")

                try await model.openPreview()
                try context.require(
                    "\(shape) is shown enlarged", await E2EWait.until { ui.previewPanel?.isVisible == true })
                let preview = try context.unwrap("the enlarged capture", ui.previewPanel)
                let content = try context.unwrap("its content", preview.contentView)
                await E2ESnapshot.settle(content)
                let room = preview.screen?.visibleFrame ?? .zero
                context.check(
                    "\(shape) enlarged is inside the display", room.contains(preview.frame),
                    "\(preview.frame) in \(room)")
                context.snapshot(content, shot: "preview-\(shape)")
                model.dismiss()
                _ = await E2EWait.until { ui.panel == nil && ui.previewPanel == nil }
            }
        }

        private static func faults(
            of place: Place, ending: Ending, in work: URL, _ harness: E2EHarness, _ context: ScenarioContext
        ) async throws -> [String] {
            let (folder, library) = (work.appending(path: "saved"), work.appending(path: "library"))
            for folder in [folder, library] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let destination = GitHubDestination(owner: "fixture", repository: "private-captures")
            let (folderBookmark, libraryBookmark) = (try folder.bookmarkData(), try library.bookmarkData())
            switch ending {
            case .cannot(.save): try FileManager.default.removeItem(at: folder)
            case .cannot(.library): try FileManager.default.removeItem(at: library)
            case .cannot(.upload): try harness.github.remove(for: destination)
            default: break
            }
            if ending != .cannot(.upload) {
                try harness.github.store(GitHubTokenStore.validatedToken("ghp_synthetic"), for: destination)
            }
            harness.settings.update {
                $0.autoCopy = true
                $0.autoSave = true
                $0.preferredSaveFolderBookmark = folderBookmark
                $0.keepsLocalLibrary = true
                $0.libraryFolderBookmark = libraryBookmark
                $0.githubUpload = GitHubUploadPreferences(destination: destination, automatic: true)
                $0.autoRedactsSensitiveText = place == .maskedEditor
                $0.afterCapture =
                    switch place {
                    case .editor, .maskedEditor: .openEditor
                    case .thumbnail: .showQuickActions
                    case .pin: .pin
                    }
            }
            let copies = harness.clipboard.writeCount
            let uploads = harness.github.snapshots.count
            let messages = harness.messages.values.count
            let renders = harness.exportGate.snapshotCount
            let thumbnail = harness.features.quickActions
            harness.github.holdAfterCommit = ending == .locked || ending == .closed && place != .thumbnail
            // The copy for the Library is the first to ask.
            harness.exportGate.holdNextSnapshot = ending == .closed && place == .thumbnail

            harness.app.perform(.captureRegion)
            try context.require(
                "\(place), \(ending): the region is captured",
                harness.features.capture.commitRegionNow(
                    E2EActions.desktopRect(SyntheticDesktop.notesWindow), on: harness.capture.display))
            try context.require(
                "\(place), \(ending): the work starts",
                await E2EWait.until { harness.exportGate.snapshotCount > renders })
            switch ending {
            case .closed where place == .thumbnail:
                try context.require("the thumbnail is shown", await E2EWait.until { thumbnail.isShown })
                thumbnail.dismiss()
                harness.exportGate.release()
            case .locked, .closed:
                try context.require("the upload is confirmed", await E2EWait.until { harness.github.isWaiting })
                if ending == .locked { harness.app.handle(.screenLocked) } else { harness.editors.closeAll() }
                harness.github.release()
            case .well, .cannot: break
            }
            try context.require(
                "\(place), \(ending): the work ends",
                await E2EWait.until { harness.app.automaticExportsInFlight == 0 && !harness.features.export.isBusy })

            func hasFiles(_ folder: URL) -> Bool {
                FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
                    .contains { ($0 as? URL)?.pathExtension == "png" } == true
            }
            let editor = harness.editors.controllers.last?.model
            var faults: [String] = []
            if place == .maskedEditor, let editor {
                if editor.notice != .sensitiveTextMasked(1) {
                    faults.append("masks: \(String(describing: editor.notice))")
                }
                // What waited behind it is next.
                editor.dismissNotice()
            }
            let told = harness.messages.values.dropFirst(messages)
            for output in Output.allCases {
                let isMade =
                    switch output {
                    case .copy: harness.clipboard.writeCount > copies
                    case .save: hasFiles(folder)
                    case .library: hasFiles(library)
                    case .upload: harness.github.snapshots.count > uploads
                    }
                // A lock, and closing the editor, take the permission of the Library's copy back.
                let isWithdrawn = output == .library && (ending == .locked || ending == .closed && place != .thumbnail)
                var isTold = told.contains {
                    $0.title == (output == .library ? UserMessage.libraryCopy(.busy) : .export(.busy)).title
                }
                if output != .library, case .automaticExportFailed = editor?.notice { isTold = true }
                switch (isMade, ending == .cannot(output)) {
                case (true, true): faults.append("\(output) is made without its place")
                case (false, false) where !isWithdrawn: faults.append("\(output) is missing")
                case (false, true) where !isTold: faults.append("\(output) failed in silence")
                default: break
                }
            }
            if let upload = harness.github.snapshots.dropFirst(uploads).last {
                // The person closed the thumbnail that showed it.
                var isHeld = ending == .closed && place == .thumbnail
                if thumbnail.isShown, thumbnail.capture?.uploadedURL != nil { isHeld = true }
                if case .exported(let outcome) = editor?.notice, outcome.uploadedURL != nil { isHeld = true }
                if !isHeld, !harness.features.pins.holdsUploadedLink(for: upload.documentID),
                    !told.contains(where: { $0.externalLink != nil })
                {
                    faults.append("nobody can see the link of the upload")
                }
            }
            if ending == .well, !told.isEmpty { faults.append("interrupted for nothing: \(told.map(\.title))") }
            return faults
        }
    }
#endif
