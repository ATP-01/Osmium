import SwiftUI

public struct FileBrowserView: View {
    private let container: AppContainer
    private let router: AppRouter

    @AppStorage("osmium.files.sortOption") private var storedSortRaw: String = FileSortOption.name.rawValue
    @AppStorage("osmium.files.sortAscending") private var storedSortAscending: Bool = true
    @AppStorage("osmium.files.foldersFirst") private var storedFoldersFirst: Bool = true
    @AppStorage("osmium.files.confirmDelete") private var confirmDeleteEnabled: Bool = true

    @State private var viewModel: FileBrowserViewModel

    @State private var showNewTextFileSheet = false
    @State private var showNewFolderSheet = false
    @State private var renamingItem: FileItem?
    @State private var transferRequest: TransferRequest?
    @State private var pendingDeleteItems: [FileItem] = []
    @State private var showDeleteConfirmation = false
    @State private var sharePayload: SharePayload?
    @State private var alertFailure: String?
    /// Failure that landed while a sheet/dialog covered the page:
    /// presenting under it can lose the alert with the modifier's
    /// queue stuck, so it waits for the cover to dismiss.
    @State private var pendingAlertFailures: [String] = []

    private var coverPresented: Bool {
        showNewTextFileSheet || showNewFolderSheet
            || renamingItem != nil || transferRequest != nil
            || sharePayload != nil || showDeleteConfirmation
    }

    private func mirrorFailure(_ failure: String) {
        if coverPresented {
            if !pendingAlertFailures.contains(failure) {
                pendingAlertFailures.append(failure)
            }
        } else {
            alertFailure = failure
        }
    }

    private struct TransferRequest: Identifiable {
        let id = UUID()
        let operation: FileTransferOperation
        let paths: [String]
    }

    private struct SharePayload: Identifiable {
        let id = UUID()
        let urls: [URL]
    }

    public init(directoryRelativePath: String, container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
        let savedSort = FileSortOption(rawValue: UserDefaults.standard.string(forKey: "osmium.files.sortOption") ?? "") ?? .name
        let savedAsc = UserDefaults.standard.object(forKey: "osmium.files.sortAscending") as? Bool ?? true
        let savedFolders = UserDefaults.standard.object(forKey: "osmium.files.foldersFirst") as? Bool ?? true
        self._viewModel = State(
            initialValue: FileBrowserViewModel(
                directoryRelativePath: directoryRelativePath,
                service: container.documentFileService,
                defaultSort: savedSort,
                defaultAscending: savedAsc,
                defaultFoldersFirst: savedFolders,
                onStorageChanged: {
                    await container.refreshAll()
                }
            )
        )
    }

    public var body: some View {
        List {
            Section {
                breadcrumbBar
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            }

            if viewModel.isSearching {
                Section {
                    Picker("files.search.scope", selection: $viewModel.searchScope) {
                        Text("files.search.scope.current").tag(FileSearchScope.currentFolder)
                        Text("files.search.scope.recursive").tag(FileSearchScope.recursive)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                }
            }

            if let errorMessage = viewModel.errorMessage {
                Section("common.error") {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            Section {
                if viewModel.items.isEmpty && !viewModel.isLoading {
                    emptyStateView
                } else {
                    ForEach(viewModel.items) { item in
                        fileRow(item)
                    }
                }
            } header: {
                HStack {
                    Text(LocalizedStringKey(viewModel.isSearching ? "files.section.search_results" : "files.section.items"))
                    Spacer()
                    Text("\(viewModel.items.count)")
                        .monospacedDigit()
                }
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("files.list")
        .navigationTitle(viewModel.displayTitle)
        .navigationBarTitleDisplayMode(viewModel.directoryRelativePath.isEmpty ? .large : .inline)
        .searchable(
            text: $viewModel.searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: Text("files.search.prompt")
        )
        .refreshable {
            await viewModel.reload()
        }
        .onChange(of: viewModel.errorMessage) { _, failure in
            // Only search-as-you-type reload failures stay inline
            // (a popup would dismiss the keyboard mid-typing);
            // delete/share/sort/write failures alert by source,
            // not by whether search text happens to be present.
            if let failure, !viewModel.errorIsSearchReload {
                mirrorFailure(failure)
            }
            // errorMessage -> nil is NOT recovery proof: reload
            // clears it at start and on unrelated success. A
            // failure queued under a cover was never reported,
            // so it still alerts after dismissal.
        }
        .onChange(of: coverPresented) { _, presented in
            if presented, let failure = alertFailure {
                // An already-open context/Add menu can open a cover
                // inside the alert's 600ms presentation delay (menus
                // are separate presentations the modifier's content
                // gating cannot reach): park the failure under the
                // cover instead of presenting underneath it.
                if !pendingAlertFailures.contains(failure) {
                    pendingAlertFailures.append(failure)
                }
                alertFailure = nil
            }
            if !presented, let pending = pendingAlertFailures.first {
                pendingAlertFailures.removeFirst()
                alertFailure = pending
            }
        }
        .onChange(of: alertFailure) { _, failure in
            // Previous under-cover failure dismissed: surface the
            // next queued one (none lost to a single-slot overwrite).
            if failure == nil, !coverPresented,
                let pending = pendingAlertFailures.first {
                pendingAlertFailures.removeFirst()
                alertFailure = pending
            }
        }
        .failureAlert(message: $alertFailure)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if viewModel.isSelecting {
                    Button(LocalizedStringKey(viewModel.selectedPaths.count == viewModel.items.count ? "files.action.deselect_all" : "files.action.select_all")) {
                        viewModel.toggleSelectAll()
                    }
                    .disabled(viewModel.items.isEmpty)

                    Button("common.done") {
                        viewModel.exitSelectionMode()
                    }
                    .fontWeight(.semibold)
                } else {
                    if !viewModel.items.isEmpty {
                        Button("files.action.select") {
                            viewModel.isSelecting = true
                        }
                        .accessibilityIdentifier("files.toolbar.select")
                    }

                    sortMenu

                    Menu {
                        Button {
                            showNewTextFileSheet = true
                        } label: {
                            Label("files.action.new_text_file", systemImage: "doc.badge.plus")
                        }
                        .disabled(alertFailure != nil)
                        .accessibilityIdentifier("files.action.newTextFile")

                        Button {
                            showNewFolderSheet = true
                        } label: {
                            Label("files.action.new_folder", systemImage: "folder.badge.plus")
                        }
                        .disabled(alertFailure != nil)
                        .accessibilityIdentifier("files.action.newFolder")
                    } label: {
                        Label("common.create", systemImage: "plus")
                    }
                    .disabled(alertFailure != nil)
                    .accessibilityIdentifier("files.toolbar.add")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if viewModel.isSelecting {
                selectionActionBar
                    .disabled(alertFailure != nil)
            }
        }
        .task(id: viewModel.directoryRelativePath) {
            syncSortFromDefaults()
            await viewModel.reload()
        }
        .onChange(of: viewModel.searchText) { _, _ in
            Task { await viewModel.reload(fromSearch: true) }
        }
        .onChange(of: viewModel.searchScope) { _, _ in
            Task { await viewModel.reload() }
        }
        .onChange(of: storedSortRaw) { _, _ in
            syncSortFromDefaults()
            Task { await viewModel.reload() }
        }
        .onChange(of: storedSortAscending) { _, newValue in
            // The sort menu already applied + reloaded its own toggle; only
            // an external defaults change needs syncing here.
            guard viewModel.sortAscending != newValue else { return }
            syncSortFromDefaults()
            Task { await viewModel.reload() }
        }
        .onChange(of: storedFoldersFirst) { _, _ in
            syncSortFromDefaults()
            Task { await viewModel.reload() }
        }
        .sheet(isPresented: $showNewTextFileSheet) {
            NewTextFileSheet(parentDisplayPath: absoluteDirectoryPath) { name, content in
                let outcome = await viewModel.createTextFile(named: name, content: content)
                return outcome.error
            }
        }
        .sheet(isPresented: $showNewFolderSheet) {
            NewFolderSheet(parentDisplayPath: absoluteDirectoryPath) { name in
                await viewModel.createFolder(named: name)
            }
        }
        .sheet(item: $renamingItem) { item in
            RenameItemSheet(currentName: item.name) { newName in
                await viewModel.renameItem(at: item.relativePath, to: newName)
            }
        }
        .sheet(item: $transferRequest) { request in
            FileDestinationPickerSheet(
                operation: request.operation,
                itemCount: request.paths.count,
                currentDirectory: viewModel.directoryRelativePath,
                service: container.documentFileService
            ) { destinationRelativePath in
                await viewModel.performTransfer(
                    operation: request.operation,
                    paths: request.paths,
                    destinationRelativePath: destinationRelativePath
                )
            }
        }
        .sheet(item: $sharePayload) { payload in
            ActivityShareSheet(items: payload.urls)
        }
        .confirmationDialog(
            deleteConfirmationTitle,
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("common.delete", role: .destructive) {
                let paths = pendingDeleteItems.map(\.relativePath)
                pendingDeleteItems.removeAll()
                Task { await viewModel.deletePaths(paths) }
            }
            Button("common.cancel", role: .cancel) {
                pendingDeleteItems.removeAll()
            }
        } message: {
            Text("files.delete.confirm_message")
        }
    }

    /// Real path of the directory on screen, shown in creation sheets so
    /// "new folder" always names where the folder will be created.
    private var absoluteDirectoryPath: String {
        let relative = viewModel.directoryRelativePath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if relative.isEmpty {
            return container.documentsRootURL.path
        }
        return container.documentsRootURL
            .appendingPathComponent(relative, isDirectory: true).path
    }

    // MARK: - Subviews

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(viewModel.breadcrumbs.enumerated()), id: \.element.id) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }

                    let isCurrent = crumb.relativePath == viewModel.directoryRelativePath
                    Button {
                        if !isCurrent {
                            router.navigateToDirectory(crumb.relativePath)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if index == 0 {
                                Image(systemName: "folder.fill")
                                    .font(.caption)
                                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                            }
                            Text(crumb.title)
                                .font(.caption.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            isCurrent ? Color.accentColor.opacity(0.12) : Color.clear,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isCurrent)
                }
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: viewModel.isSearching ? "magnifyingglass" : "folder")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(LocalizedStringKey(viewModel.isSearching ? "files.empty.search" : "files.empty.folder"))
                .font(.headline)

            if !viewModel.isSearching {
                HStack(spacing: 12) {
                    Button {
                        showNewTextFileSheet = true
                    } label: {
                        Label("files.action.new_text_file", systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("files.empty.newTextFile")

                    Button {
                        showNewFolderSheet = true
                    } label: {
                        Label("files.action.new_folder", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("files.empty.newFolder")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    @ViewBuilder
    private func fileRow(_ item: FileItem) -> some View {
        let isSelected = viewModel.selectedPaths.contains(item.relativePath)

        Button {
            if viewModel.isSelecting {
                viewModel.toggleSelection(for: item.relativePath)
            } else {
                openItem(item)
            }
        } label: {
            HStack(spacing: 12) {
                if viewModel.isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                }

                Image(systemName: item.systemImage)
                    .font(.body.weight(.medium))
                    .foregroundStyle(item.isDirectory ? Color.blue : Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(
                        (item.isDirectory ? Color.blue : Color.accentColor).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if item.isDirectory {
                            Text(
                                String(
                                    format: NSLocalizedString("files.folder.items_count", comment: ""),
                                    item.childCount ?? 0
                                )
                            )
                        } else {
                            Text(ByteFormatter.format(item.size))
                        }
                        Text("·")
                        Text(item.modifiedAt, format: .dateTime.month().day().hour().minute())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                    if viewModel.isSearching && item.parentRelativePath != viewModel.directoryRelativePath {
                        Text(item.parentRelativePath.isEmpty ? "Documents" : "Documents/\(item.parentRelativePath)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if !viewModel.isSelecting {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("files.row.\(item.name)")
        .contextMenu {
            if !item.isDirectory {
                Menu {
                    Button {
                        router.push(
                            .fileViewer(location: .documents(relativePath: item.relativePath), mode: .auto),
                            in: .files
                        )
                    } label: {
                        Label("editor.mode.auto", systemImage: EditorOpenMode.auto.systemImage)
                    }
                    ForEach(EditorOpenMode.manualChoices) { mode in
                        Button {
                            router.push(
                                .fileViewer(
                                    location: .documents(relativePath: item.relativePath),
                                    mode: mode
                                ),
                                in: .files
                            )
                        } label: {
                            Label(LocalizedStringKey(mode.titleKey), systemImage: mode.systemImage)
                        }
                    }
                } label: {
                    Label("editor.action.open_as", systemImage: "ellipsis.circle")
                }

                Button {
                    router.push(.fileEditor(relativePath: item.relativePath), in: .files)
                } label: {
                    Label("files.action.edit_text", systemImage: "pencil")
                }
            }

            Button {
                router.push(.fileInspector(relativePath: item.relativePath), in: .files)
            } label: {
                Label("files.action.info", systemImage: "info.circle")
            }

            Divider()

            Button {
                renamingItem = item
            } label: {
                Label("files.action.rename", systemImage: "pencil.line")
            }
            .disabled(alertFailure != nil)

            Button {
                transferRequest = TransferRequest(operation: .copy, paths: [item.relativePath])
            } label: {
                Label("files.action.copy_to", systemImage: "doc.on.doc")
            }
            .disabled(alertFailure != nil)

            Button {
                transferRequest = TransferRequest(operation: .move, paths: [item.relativePath])
            } label: {
                Label("files.action.move_to", systemImage: "folder")
            }
            .disabled(alertFailure != nil)

            Button {
                sharePayload = SharePayload(urls: [item.url])
            } label: {
                Label("files.action.share", systemImage: "square.and.arrow.up")
            }
            .disabled(alertFailure != nil)

            Divider()

            Button(role: .destructive) {
                requestDelete([item])
            } label: {
                Label("common.delete", systemImage: "trash")
            }
            .disabled(alertFailure != nil)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !viewModel.isSelecting {
                Button(role: .destructive) {
                    requestDelete([item])
                } label: {
                    Label("common.delete", systemImage: "trash")
                }

                Button {
                    renamingItem = item
                } label: {
                    Label("files.action.rename", systemImage: "pencil")
                }
                .tint(.orange)
            }
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("files.sort.by", selection: Binding(
                get: { viewModel.sortOption },
                set: { newValue in
                    viewModel.sortOption = newValue
                    storedSortRaw = newValue.rawValue
                    Task { await viewModel.reload() }
                }
            )) {
                Text("files.sort.name").tag(FileSortOption.name)
                Text("files.sort.date").tag(FileSortOption.modifiedDate)
                Text("files.sort.size").tag(FileSortOption.size)
                Text("files.sort.kind").tag(FileSortOption.kind)
            }

            Divider()

            Button {
                viewModel.sortAscending.toggle()
                storedSortAscending = viewModel.sortAscending
                Task { await viewModel.reload() }
            } label: {
                Label(
                    LocalizedStringKey(viewModel.sortAscending ? "files.sort.ascending" : "files.sort.descending"),
                    systemImage: viewModel.sortAscending ? "arrow.up" : "arrow.down"
                )
            }

            Toggle(isOn: Binding(
                get: { viewModel.foldersFirst },
                set: { newValue in
                    viewModel.foldersFirst = newValue
                    storedFoldersFirst = newValue
                    Task { await viewModel.reload() }
                }
            )) {
                Text("files.sort.folders_first")
            }
        } label: {
            Label("files.sort.by", systemImage: "arrow.up.arrow.down")
        }
        .disabled(alertFailure != nil)
        .accessibilityIdentifier("files.toolbar.sort")
    }

    private var selectionActionBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                selectionToolbarButton(
                    title: "files.action.copy",
                    systemImage: "doc.on.doc",
                    disabled: viewModel.selectedPaths.isEmpty
                ) {
                    transferRequest = TransferRequest(
                        operation: .copy,
                        paths: Array(viewModel.selectedPaths)
                    )
                }

                selectionToolbarButton(
                    title: "files.action.move",
                    systemImage: "folder",
                    disabled: viewModel.selectedPaths.isEmpty
                ) {
                    transferRequest = TransferRequest(
                        operation: .move,
                        paths: Array(viewModel.selectedPaths)
                    )
                }

                selectionToolbarButton(
                    title: "files.action.share",
                    systemImage: "square.and.arrow.up",
                    disabled: viewModel.selectedPaths.isEmpty
                ) {
                    let paths = Array(viewModel.selectedPaths)
                    let urls = viewModel.shareURLs(for: paths)
                    if urls.count == paths.count, !urls.isEmpty {
                        sharePayload = SharePayload(urls: urls)
                    } else {
                        // Never silently share a subset of the selection.
                        let message = String(
                            format: NSLocalizedString("files.share.unresolved", comment: ""),
                            paths.count - urls.count
                        )
                        viewModel.publishShareFailure(message)
                        // Direct mirror: a repeat tap with the same
                        // unresolved count leaves errorMessage
                        // unchanged, so onChange would not re-alert.
                        mirrorFailure(message)
                    }
                }

                selectionToolbarButton(
                    title: "common.delete",
                    systemImage: "trash",
                    tint: .red,
                    disabled: viewModel.selectedPaths.isEmpty
                ) {
                    requestDelete(viewModel.selectedItems)
                }
            }
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func selectionToolbarButton(
        title: LocalizedStringKey,
        systemImage: String,
        tint: Color = .accentColor,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.body)
                Text(title)
                    .font(.caption2)
            }
            .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : tint)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Helpers

    private func openItem(_ item: FileItem) {
        if item.isDirectory {
            router.push(.fileDirectory(relativePath: item.relativePath), in: .files)
        } else {
            router.push(
                .fileViewer(location: .documents(relativePath: item.relativePath), mode: .auto),
                in: .files
            )
        }
    }

    private func requestDelete(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        if confirmDeleteEnabled {
            pendingDeleteItems = items
            showDeleteConfirmation = true
        } else {
            let paths = items.map(\.relativePath)
            Task { await viewModel.deletePaths(paths) }
        }
    }

    private var deleteConfirmationTitle: String {
        if pendingDeleteItems.count == 1, let first = pendingDeleteItems.first {
            return String(
                format: NSLocalizedString("files.delete.confirm_single", comment: ""),
                first.name
            )
        }
        return String(
            format: NSLocalizedString("files.delete.confirm_multiple", comment: ""),
            pendingDeleteItems.count
        )
    }

    private func syncSortFromDefaults() {
        viewModel.sortOption = FileSortOption(rawValue: storedSortRaw) ?? .name
        viewModel.sortAscending = storedSortAscending
        viewModel.foldersFirst = storedFoldersFirst
    }
}
