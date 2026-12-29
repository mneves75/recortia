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

    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            if let root = model.rootURL {
                libraryContent(root: root)
            } else {
                emptyFolderState
            }
        }
        .frame(minWidth: 680, minHeight: 440)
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

    private func libraryContent(root: URL) -> some View {
        HStack(spacing: 0) {
            librarySidebar
            Divider()
            VStack(spacing: 0) {
                if let error = model.lastError {
                    Label(Self.errorMessage(for: error), systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, DesignTokens.Space.m)
                        .padding(.vertical, DesignTokens.Space.xs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control))
                        .overlay {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
                                .strokeBorder(Color(nsColor: .systemRed).opacity(0.6), lineWidth: 1)
                        }
                        .padding([.horizontal, .top], DesignTokens.Space.s)
                        .accessibilityIdentifier("library.errorBanner")
                }
                let displayed = model.filteredItems
                if displayed.isEmpty {
                    ContentUnavailableView(
                        "No Captures",
                        systemImage: "photo",
                        description: Text("Captures saved to your library appear here.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.viewMode == .grid {
                    gridView(items: displayed, root: root)
                } else {
                    listView(items: displayed, root: root)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                Button(action: { searchFocused = true }) {
                    EmptyView()
                }
                .keyboardShortcut("k", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
        .toolbar { libraryToolbar(root: root) }
    }

    private var librarySidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                Text("Library")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, DesignTokens.Space.s)
                    .padding(.top, DesignTokens.Space.xs)
                sidebarRow(
                    title: String(localized: "All Captures (\(model.items.count))"),
                    systemImage: "photo.stack",
                    folder: nil
                )
                sidebarRow(
                    title: String(localized: "Unfiled (\(model.unfiledCount))"),
                    systemImage: "tray",
                    folder: ""
                )
                if !model.folders.isEmpty {
                    Text("Apps")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DesignTokens.Space.s)
                        .padding(.top, DesignTokens.Space.s)
                    ForEach(model.folders) { folder in
                        sidebarRow(
                            title: "\(folder.name) (\(folder.count))",
                            systemImage: "folder",
                            folder: folder.name
                        )
                    }
                }
            }
            .padding(DesignTokens.Space.s)
        }
        .frame(width: 196)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sidebarRow(title: String, systemImage: String, folder: String?) -> some View {
        let isSelected = model.selectedFolder == folder
        return Button {
            model.selectedFolder = folder
        } label: {
            Label(title, systemImage: systemImage)
                .lineLimit(1)
                .truncationMode(.middle)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DesignTokens.Space.s)
                .padding(.vertical, 6)
                .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control))
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
                        .fill(isSelected ? Color.accentColor.opacity(0.16) : .clear)
                )
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }

    @ToolbarContentBuilder
    private func libraryToolbar(root: URL) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            TextField("Search captures… (⌘K)", text: $model.searchQuery)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .frame(width: 160)
                .accessibilityIdentifier("library.search")
        }
        ToolbarSpacer(.fixed, placement: .navigation)
        ToolbarItemGroup(placement: .navigation) {
            viewModeToggle(
                title: String(localized: "Grid view"), systemImage: "square.grid.2x2", mode: .grid,
                identifier: "library.viewMode.grid")
            viewModeToggle(
                title: String(localized: "List view"), systemImage: "list.bullet", mode: .list,
                identifier: "library.viewMode.list")
        }
        ToolbarSpacer(.flexible)
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                let targets = model.selectedItems
                guard (StitchLayout.minItems...StitchLayout.maxItems).contains(targets.count) else { return }
                Task {
                    guard let destination = await FilePanelPresenter.saveStitchPanel() else { return }
                    _ = await model.stitchSelected(targets, in: root, to: destination)
                }
            } label: {
                Label(String(localized: "Stitch…"), systemImage: "square.grid.3x1.below.line.grid.1x2")
            }
            .labelStyle(.iconOnly)
            .help(Text("Stitch…"))
            .disabled(!model.canStitchSelection)
            .accessibilityIdentifier("library.stitch")
            Button {
                let targets = model.filteredItems
                guard !targets.isEmpty else { return }
                Task {
                    guard let destination = await FilePanelPresenter.savePDFPanel() else { return }
                    _ = await model.exportPDF(targets, in: root, to: destination)
                }
            } label: {
                Label(String(localized: "Export PDF…"), systemImage: "doc.richtext")
            }
            .labelStyle(.iconOnly)
            .help(Text("Export PDF…"))
            .disabled(model.isReloading || model.filteredItems.isEmpty)
            .accessibilityIdentifier("library.exportPDF")
            Menu {
                Button("Move Older Than 7 Days to Trash") {
                    model.trashOlderThan(.sevenDays, in: root)
                }
                Button("Move Older Than 30 Days to Trash") {
                    model.trashOlderThan(.thirtyDays, in: root)
                }
            } label: {
                Label(String(localized: "Clean Up"), systemImage: "trash.slash")
            }
            .labelStyle(.iconOnly)
            .help(Text("Clean Up"))
            .disabled(model.isReloading || model.items.isEmpty)
            .accessibilityIdentifier("library.cleanup")
            Button {
                model.undoLastTrash(in: root)
            } label: {
                Label(String(localized: "Undo Trash"), systemImage: "arrow.uturn.backward")
            }
            .labelStyle(.iconOnly)
            .help(Text("Undo Trash"))
            .disabled(!model.canUndoTrash)
            .keyboardShortcut("z", modifiers: .command)
            .accessibilityIdentifier("library.undoTrash")
            Button {
                Task.immediate { await model.reloadOffMain(root: root) }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .labelStyle(.iconOnly)
            .help(Text("Refresh"))
            .accessibilityIdentifier("library.refresh")
        }
    }

    private func viewModeToggle(
        title: String, systemImage: String, mode: LibraryViewMode, identifier: String
    ) -> some View {
        let isSelected = model.viewMode == mode
        return Toggle(
            isOn: Binding(
                get: { isSelected },
                set: { on in
                    if on { model.viewMode = mode }
                })
        ) {
            Label(title, systemImage: systemImage)
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help(title)
        .accessibilityRepresentation {
            Button(title) { model.viewMode = mode }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .accessibilityIdentifier(identifier)
    }

    private func gridView(items: [Domain.LibraryItem], root: URL) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 184, maximum: 244), spacing: 14)], spacing: 14) {
                ForEach(items) { item in
                    let url = model.fileURL(for: item, in: root)
                    LibraryGridCard(
                        model: model,
                        item: item,
                        root: root,
                        isSelected: model.selection.contains(item.id),
                        onOpen: { onOpenInEditor(url) },
                        onReveal: { onRevealInFinder(url) }
                    )
                }
            }
            .padding(DesignTokens.Space.l)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
    }

    private func listView(items: [Domain.LibraryItem], root: URL) -> some View {
        List(items, selection: $model.selection) { item in
            let url = model.fileURL(for: item, in: root)
            let isSelected = model.selection.contains(item.id)
            HStack(spacing: 10) {
                Button {
                    model.toggleSelection(item.id, extending: true)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(isSelected ? "Deselect item" : "Select item"))
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.filename)
                        .lineLimit(1)
                    Text(item.folderName ?? String(localized: "Unfiled"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Open") { onOpenInEditor(url) }
                    .buttonStyle(.borderless)
                Button(role: .destructive) {
                    model.trashItems([item], in: root)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(model.isReloading)
                .accessibilityLabel(Text("Move to Trash"))
                .help("Move to Trash")
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
    }
    private static func errorMessage(for notice: LibraryErrorNotice) -> String {
        switch notice {
        case .readFolderFailed:
            String(localized: "Could not read the library folder.")
        case .trashFailed:
            String(localized: "Could not move selected captures to the Trash.")
        case .filesChanged:
            String(localized: "Some captures changed on disk. The list is up to date now; try again.")
        case .restoreFailed:
            String(localized: "Could not restore items from the Trash.")
        case .restoreNameTaken:
            String(
                localized:
                    "Some captures stay in the Trash because another file now has their name. Rename that file, then undo again."
            )
        case .pdfTooManyPages(let limit):
            String(localized: "PDF export supports up to \(limit) captures at once.")
        case .pdfLeftover(let name):
            String(localized: "Could not finish exporting the PDF; an incomplete file (\(name)) may remain.")
        case .pdfExportFailed:
            String(localized: "Could not export the selected captures as PDF.")
        case .stitchInvalidCount:
            String(localized: "Select 2 to 12 captures to stitch together.")
        case .stitchBudgetExceeded:
            String(localized: "Selected captures are too large to stitch into one image.")
        case .stitchLeftover(let name):
            String(localized: "Could not finish saving the stitched image; an incomplete file (\(name)) may remain.")
        case .stitchFailed:
            String(localized: "Could not stitch the selected captures.")
        }
    }
}

private struct LibraryGridCard: View {
    let model: LibraryModel
    let item: Domain.LibraryItem
    let root: URL
    let isSelected: Bool
    let onOpen: () -> Void
    let onReveal: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.xs + 2) {
            ZStack(alignment: .topLeading) {
                LibraryThumbnail(model: model, item: item, root: root)
                    .frame(height: 120)
                    .clipShape(.rect(cornerRadius: DesignTokens.Radius.control))
                    .mediaCardBorder(cornerRadius: DesignTokens.Radius.control)
                Button {
                    model.toggleSelection(item.id, extending: true)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .background(Circle().fill(.background))
                }
                .buttonStyle(.plain)
                .padding(6)
                .accessibilityLabel(Text(isSelected ? "Deselect item" : "Select item"))
            }
            Text(item.filename)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack {
                Text(item.folderName ?? String(localized: "Unfiled"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DesignTokens.Space.s)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
        .mediaCardBorder(cornerRadius: DesignTokens.Radius.card)
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                    .stroke(Color.accentColor, lineWidth: 2)
            }
        }
        .shadow(
            color: .black.opacity(isHovered ? 0.14 : 0.08),
            radius: isHovered ? 10 : 5,
            y: isHovered ? 4 : 2
        )
        .scaleEffect(isHovered && !reduceMotion ? 1.015 : 1)
        .animation(DesignTokens.Motion.snappy(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            model.toggleSelection(
                item.id, extending: flags.contains(.command) || flags.contains(.shift))
        }
        .contextMenu {
            Button("Open in Editor", action: onOpen)
            Button("Reveal in Finder", action: onReveal)
            if model.canStitchSelection {
                Button(String(localized: "Stitch Selected…")) {
                    let targets = model.selectedItems
                    Task {
                        guard let destination = await FilePanelPresenter.saveStitchPanel() else { return }
                        _ = await model.stitchSelected(targets, in: root, to: destination)
                    }
                }
            }
            Divider()
            Button("Move to Trash", role: .destructive) {
                model.trashItems([item], in: root)
            }
            .disabled(model.isReloading)
        }
    }
}

private struct LibraryThumbnail: View {
    let model: LibraryModel
    let item: Domain.LibraryItem
    let root: URL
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
        .task(id: item.id) {
            let thumbnail = await model.loadThumbnail(for: item, in: root)
            guard !Task.isCancelled else { return }
            image = thumbnail.map { cg in
                NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }
}
