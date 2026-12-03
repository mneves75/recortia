import AppKit
import Domain
import Features
import SwiftUI

/// Native SwiftUI browser for the opt-in sanitized local capture library (ADR-015).
struct LibraryView: View {
    @Bindable var model: LibraryModel
    let onChooseFolder: () -> Void
    let onOpenInEditor: (URL) -> Void
    let onRevealInFinder: (URL) -> Void
    let onCopy: (Domain.LibraryItem) -> Void

    @FocusState private var searchFocused: Bool
    @State private var newFolderTargets: [Domain.LibraryItem]?
    @State private var newFolderName = ""
    /// The grid's anchor for ⇧-click range selection.
    @State private var anchor: String?

    var body: some View {
        Group {
            if model.rootURL != nil {
                libraryContent
            } else {
                emptyFolderState
            }
        }
        .frame(minWidth: 680, minHeight: 440)
        .sheet(isPresented: Binding(get: { model.organizePlan != nil }, set: { if !$0 { model.cancelOrganize() } })) {
            OrganizeSheet(model: model)
        }
        .alert(
            "New Folder",
            isPresented: Binding(get: { newFolderTargets != nil }, set: { if !$0 { newFolderTargets = nil } })
        ) {
            TextField("Folder name", text: $newFolderName)
                .accessibilityIdentifier("library.newFolder.name")
            Button("Cancel", role: .cancel) { newFolderTargets = nil }
            Button("Move") {
                let targets = newFolderTargets ?? []
                let name = newFolderName
                newFolderTargets = nil
                Task { await model.moveToNewFolder(targets, named: name) }
            }
            .accessibilityIdentifier("library.newFolder.confirm")
        }
    }

    private var emptyFolderState: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("Local Library is Off")
                .font(.title3.weight(.semibold))
            Text(
                "Choose a folder in Settings › Export to keep sanitized copies of your captures on this Mac. Unredacted originals are never stored."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            Button("Choose Library Folder…", action: onChooseFolder)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("library.chooseFolder")
        }
        .padding(32)
    }

    private var libraryContent: some View {
        NavigationSplitView {
            List(selection: $model.selectedFolder) {
                Section("Library") {
                    Label("All Captures (\(model.items.count))", systemImage: "photo.stack")
                        .tag(String?.none)
                    Label("Unfiled (\(model.items.filter { $0.folderName == nil }.count))", systemImage: "tray")
                        .tag(String?.some(""))
                }
                if !model.folders.isEmpty {
                    Section("Folders") {
                        ForEach(model.folders) { folder in
                            Label("\(folder.name) (\(folder.count))", systemImage: "folder")
                                .tag(String?.some(folder.name))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 240)
            .accessibilityIdentifier("library.sidebar")
        } detail: {
            VStack(spacing: 0) {
                toolbar
                Divider()
                if let failure = model.lastFailure {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(Self.message(for: failure))
                            .font(.callout)
                        Spacer()
                        Button("Dismiss") { model.clearFailure() }
                            .buttonStyle(.borderless)
                    }
                    .padding(8)
                    .accessibilityIdentifier("library.failure")
                }
                let displayed = model.filteredItems
                if displayed.isEmpty {
                    ContentUnavailableView(
                        "No Captures", systemImage: "photo",
                        description: Text("Captures saved to your library appear here."))
                } else if model.viewMode == .grid {
                    gridView(items: displayed)
                } else {
                    listView(items: displayed)
                }
                Divider()
                selectionBar
            }
        }
    }

    static func message(for failure: LibraryFailure) -> String {
        switch failure {
        case .unreadable: String(localized: "Could not read the library folder.")
        case .trashFailed: String(localized: "Could not move the selected captures to the Trash.")
        case .restoreFailed: String(localized: "Could not restore captures from the Trash.")
        case .moveFailed: String(localized: "Could not move the selected captures.")
        case .invalidFolderName: String(localized: "That folder name cannot be used.")
        case .copyFailed: String(localized: "Could not copy the capture.")
        case .busy: String(localized: "Another export is running. Try again in a moment.")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            TextField("Search captures (⌘K)", text: $model.searchQuery)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .frame(minWidth: 120, maxWidth: 260)
                .layoutPriority(1)
                .accessibilityIdentifier("library.search")
                // The ⌘K shortcut's button takes no toolbar width.
                .background {
                    Button("Search") { searchFocused = true }
                        .keyboardShortcut("k", modifiers: .command)
                        .hidden()
                }
            Picker("View", selection: $model.viewMode) {
                Image(systemName: "square.grid.2x2")
                    .accessibilityLabel(Text("Grid"))
                    .tag(LibraryViewMode.grid)
                Image(systemName: "list.bullet")
                    .accessibilityLabel(Text("List"))
                    .tag(LibraryViewMode.list)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 72)
            .accessibilityIdentifier("library.viewMode")
            Spacer(minLength: 0)
            Button("Organize Now…") { Task { await model.prepareOrganize() } }
                .fixedSize()
                .accessibilityIdentifier("library.organize")
            Menu("Clean Up") {
                Button("Move Older Than 7 Days to Trash") { Task { await model.trashOlderThan(.sevenDays) } }
                Button("Move Older Than 30 Days to Trash") { Task { await model.trashOlderThan(.thirtyDays) } }
            }
            .fixedSize()
            .accessibilityIdentifier("library.cleanup")
            Button("Undo") { Task { await model.undo() } }
                .disabled(!model.canUndo)
                .keyboardShortcut(searchFocused ? nil : KeyboardShortcut("z", modifiers: .command))
                .fixedSize()
                .accessibilityIdentifier("library.undo")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// Actions on the selection. Their shortcuts (not the buttons) stay off while the search field
    /// has focus, so ⌘C, ⌘A, ⌘Z, ⌘⌫ and Return keep their text meaning there. A narrow window
    /// drops the count first, then shows the actions as icons (with tooltips), never truncated.
    private var selectionBar: some View {
        ViewThatFits(in: .horizontal) {
            selectionActions(showsCount: true, iconsOnly: false)
            selectionActions(showsCount: false, iconsOnly: false)
            selectionActions(showsCount: false, iconsOnly: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func selectionActions(showsCount: Bool, iconsOnly: Bool) -> some View {
        let selected = model.selectedItems
        let shortcutsOff = searchFocused
        let style = SelectionLabelStyle(iconsOnly: iconsOnly)
        return HStack(spacing: 10) {
            if showsCount {
                Text(
                    selected.isEmpty
                        ? String(localized: "No selection") : String(localized: "\(selected.count) selected")
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityIdentifier("library.selectionCount")
            }
            Spacer(minLength: 0)
            Button {
                model.selectAll()
            } label: {
                Label("Select All", systemImage: "checkmark.circle")
            }
            .keyboardShortcut(shortcutsOff ? nil : KeyboardShortcut("a", modifiers: .command))
            .disabled(model.filteredItems.isEmpty)
            .help(Text("Select All"))
            .accessibilityIdentifier("library.selectAll")
            Button {
                open(selected)
            } label: {
                Label("Open", systemImage: "pencil.and.outline")
            }
            .keyboardShortcut(shortcutsOff ? nil : KeyboardShortcut(.return, modifiers: []))
            .disabled(selected.isEmpty)
            .help(Text("Open"))
            .accessibilityIdentifier("library.open")
            Button {
                if let first = selected.first { onCopy(first) }
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .keyboardShortcut(shortcutsOff ? nil : KeyboardShortcut("c", modifiers: .command))
            .disabled(selected.count != 1)
            .help(Text("Copy"))
            .accessibilityIdentifier("library.copy")
            moveMenu(for: selected)
                .disabled(selected.isEmpty)
            Button(role: .destructive) {
                Task { await model.trash(selected) }
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
            .keyboardShortcut(shortcutsOff ? nil : KeyboardShortcut(.delete, modifiers: .command))
            .disabled(selected.isEmpty)
            .help(Text("Move to Trash"))
            .accessibilityIdentifier("library.trash")
        }
        .labelStyle(style)
    }

    private func moveMenu(for targets: [Domain.LibraryItem]) -> some View {
        Menu {
            Button("Unfiled") { Task { await model.move(targets, toFolder: nil) } }
            if !model.folders.isEmpty {
                Divider()
                ForEach(model.folders) { folder in
                    Button(folder.name) { Task { await model.move(targets, toFolder: folder.name) } }
                }
            }
            Divider()
            Button("New Folder…") {
                newFolderName = ""
                newFolderTargets = targets
            }
        } label: {
            Label("Move To", systemImage: "folder")
        }
        .help(Text("Move To"))
        .fixedSize()
        .accessibilityIdentifier("library.moveTo")
    }

    private func open(_ targets: [Domain.LibraryItem]) {
        Task {
            // At most a few editors at once, as File › Open allows.
            for item in targets.prefix(10) {
                if let url = await model.fileURL(for: item) { onOpenInEditor(url) }
            }
        }
    }

    private func reveal(_ item: Domain.LibraryItem) {
        Task { if let url = await model.fileURL(for: item) { onRevealInFinder(url) } }
    }

    /// Click selects one, ⌘-click toggles, ⇧-click extends from the last clicked capture.
    private func select(_ item: Domain.LibraryItem, in items: [Domain.LibraryItem]) {
        // Choosing a capture hands the keyboard back to the library's shortcuts.
        searchFocused = false
        let flags = NSEvent.modifierFlags
        let path = item.relativePath
        if flags.contains(.command) {
            if model.selection.contains(path) { model.selection.remove(path) } else { model.selection.insert(path) }
            anchor = path
        } else if flags.contains(.shift), let anchor, let from = items.firstIndex(where: { $0.relativePath == anchor }),
            let to = items.firstIndex(where: { $0.relativePath == path })
        {
            model.selection = Set(items[min(from, to)...max(from, to)].map(\.relativePath))
        } else {
            model.selection = [path]
            anchor = path
        }
    }

    @ViewBuilder
    private func itemMenu(_ item: Domain.LibraryItem) -> some View {
        let targets = model.selection.contains(item.relativePath) ? model.selectedItems : [item]
        Button("Open in Editor") { open(targets) }
        Button("Copy") { onCopy(item) }
        Button("Reveal in Finder") { reveal(item) }
        moveMenu(for: targets)
        Divider()
        Button("Move to Trash", role: .destructive) { Task { await model.trash(targets) } }
    }

    private func gridView(items: [Domain.LibraryItem]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 240), spacing: 12)], spacing: 12) {
                ForEach(items) { item in
                    let selected = model.selection.contains(item.relativePath)
                    VStack(alignment: .leading, spacing: 6) {
                        LibraryThumbnail(model: model, item: item)
                            .frame(height: 120)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        Text(item.filename)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack {
                            Text(item.folderName ?? String(localized: "Unfiled"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(8)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                    .onTapGesture(count: 2) { open([item]) }
                    .onTapGesture { select(item, in: items) }
                    .contextMenu { itemMenu(item) }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { select(item, in: items) }
                }
            }
            .padding(12)
        }
    }

    private func listView(items: [Domain.LibraryItem]) -> some View {
        List(items, id: \.relativePath, selection: $model.selection) { item in
            HStack(spacing: 10) {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.filename)
                        .lineLimit(1)
                    Text(item.folderName ?? String(localized: "Unfiled"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(item.createdAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .contextMenu { itemMenu(item) }
        }
        .contextMenu(forSelectionType: String.self) { _ in
        } primaryAction: { paths in
            open(items.filter { paths.contains($0.relativePath) })
        }
        .onChange(of: model.selection) { _, selection in if !selection.isEmpty { searchFocused = false } }
        .accessibilityIdentifier("library.list")
    }
}

/// Organize Now: the planned moves, then one confirmation (undoable as one step).
private struct OrganizeSheet: View {
    let model: LibraryModel

    var body: some View {
        let plan = model.organizePlan ?? []
        VStack(alignment: .leading, spacing: 12) {
            Text("Organize Now")
                .font(.title3.weight(.semibold))
            if plan.isEmpty {
                Text("Every unfiled capture with a known app is already in its folder.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("library.organize.empty")
            } else {
                Text("These unfiled captures move to the folder of the app they were captured from.")
                    .foregroundStyle(.secondary)
                List(plan) { move in
                    HStack {
                        Text(move.item.filename)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Image(systemName: "arrow.right")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Label(move.folderName, systemImage: "folder")
                    }
                }
                .frame(minHeight: 160)
                .accessibilityIdentifier("library.organize.plan")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelOrganize() }
                    .keyboardShortcut(.cancelAction)
                Button(plan.isEmpty ? String(localized: "Done") : String(localized: "Organize \(plan.count)")) {
                    Task { await model.confirmOrganize() }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("library.organize.confirm")
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

private struct LibraryThumbnail: View {
    let model: LibraryModel
    let item: Domain.LibraryItem
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.tertiary)
            }
        }
        .task(id: item.relativePath) {
            guard let root = model.rootURL, let cg = await model.loadThumbnail(for: item, in: root) else {
                image = nil
                return
            }
            image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }
}

/// Title only, or icon only when the selection bar is too narrow for every title.
private struct SelectionLabelStyle: LabelStyle {
    let iconsOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconsOnly { configuration.icon } else { configuration.title }
    }
}
