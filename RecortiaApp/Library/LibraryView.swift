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
        .onAppear {
            model.reload(root: model.rootURL)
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

    private func libraryContent(root: URL) -> some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.selectedFolder }, set: { model.selectedFolder = $0 })) {
                Section("Library") {
                    Label("All Captures (\(model.items.count))", systemImage: "photo.stack")
                        .tag(String?.none)
                    let unfiled = model.items.filter { $0.folderName == nil }.count
                    Label("Unfiled (\(unfiled))", systemImage: "tray")
                        .tag(String?.some(""))
                }
                if !model.folders.isEmpty {
                    Section("Apps") {
                        ForEach(model.folders) { folder in
                            Label("\(folder.name) (\(folder.count))", systemImage: "folder")
                                .tag(String?.some(folder.name))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .frame(minWidth: 180)
        } detail: {
            VStack(spacing: 0) {
                if let error = model.lastError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .padding(8)
                }
                let displayed = model.filteredItems
                if displayed.isEmpty {
                    ContentUnavailableView(
                        "No Captures",
                        systemImage: "photo",
                        description: Text("Captures saved to your library appear here."))
                } else if model.viewMode == .grid {
                    gridView(items: displayed, root: root)
                } else {
                    listView(items: displayed, root: root)
                }
            }
            .background {
                Button(action: { searchFocused = true }) {
                    EmptyView()
                }
                .keyboardShortcut("k", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
            .toolbar { libraryToolbar(root: root) }
        }
    }

    @ToolbarContentBuilder
    private func libraryToolbar(root: URL) -> some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            TextField("Search captures… (⌘K)", text: $model.searchQuery)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .frame(width: 210)
                .accessibilityIdentifier("library.search")
        }
        ToolbarItem(placement: .principal) {
            Picker("View", selection: $model.viewMode) {
                Image(systemName: "square.grid.2x2").tag(LibraryViewMode.grid)
                Image(systemName: "list.bullet").tag(LibraryViewMode.list)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 72)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(String(localized: "Stitch…")) {
                let targets = model.selectedItems
                guard (StitchLayout.minItems...StitchLayout.maxItems).contains(targets.count) else { return }
                Task {
                    guard let destination = await FilePanelPresenter.saveStitchPanel() else { return }
                    _ = await model.stitchSelected(targets, in: root, to: destination)
                }
            }
            .disabled(!model.canStitchSelection)
            .accessibilityIdentifier("library.stitch")
            Button("Export PDF…") {
                let targets = model.filteredItems
                guard !targets.isEmpty else { return }
                Task {
                    guard let destination = await FilePanelPresenter.savePDFPanel() else { return }
                    _ = await model.exportPDF(targets, in: root, to: destination)
                }
            }
            .disabled(model.filteredItems.isEmpty)
            .accessibilityIdentifier("library.exportPDF")
            Menu("Clean Up") {
                Button("Move Older Than 7 Days to Trash") {
                    model.trashOlderThan(.sevenDays, in: root)
                }
                Button("Move Older Than 30 Days to Trash") {
                    model.trashOlderThan(.thirtyDays, in: root)
                }
            }
            .accessibilityIdentifier("library.cleanup")
            Button("Undo Trash") {
                model.undoLastTrash(in: root)
            }
            .disabled(!model.canUndoTrash)
            .keyboardShortcut("z", modifiers: .command)
            .accessibilityIdentifier("library.undoTrash")
            Button {
                model.reload(root: root)
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .accessibilityIdentifier("library.refresh")
        }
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
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.filename)
                        .lineLimit(1)
                    Text(item.folderName ?? "Unfiled")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open") { onOpenInEditor(url) }
                    .buttonStyle(.borderless)
                Button(role: .destructive) {
                    model.trashItems([item], in: root)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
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
            }
            Text(item.filename)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack {
                Text(item.folderName ?? "Unfiled")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                    .font(.caption2)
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
        .task(id: item.relativePath) {
            if let cg = await model.loadThumbnail(for: item, in: root) {
                image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            } else {
                image = nil
            }
        }
    }
}
