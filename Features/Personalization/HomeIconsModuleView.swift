import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Photo-library pick landed as a file, never as in-memory Data:
/// the size limit is checked on disk before any bytes are read, so
/// a huge ProRAW/panorama cannot jetsam the app instead of hitting
/// the size-limit popup (the Files path is bounded the same way).
private struct PickedPhotoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            // Reject oversize on disk before copying bytes anywhere.
            // Fail closed: unknown size must not copy unbounded.
            guard let size = try FileManager.default.attributesOfItem(
                atPath: received.file.path)[.size] as? Int
            else { throw AppearanceError.invalidIconImage }
            if size > IconThemeModel.maxIconBytes {
                throw AppearanceError.sizeLimitExceeded(
                    limit: IconThemeModel.maxIconBytes, actual: size)
            }
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("osmium-icon-\(UUID().uuidString)")
            do {
                try FileManager.default.copyItem(at: received.file, to: copy)
            } catch {
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
            return PickedPhotoFile(url: copy)
        }
    }
}

// MARK: - Home Screen & Icons

public struct HomeIconsModuleView: View {
    @State private var layoutModel: HomeLayoutModel
    @State private var iconModel: IconThemeModel

    @State private var snapshotName = ""
    @State private var pendingSnapshotRestore: LayoutSnapshot?
    @State private var pendingSnapshotDelete: LayoutSnapshot?
    @State private var confirmRestoreOriginal = false

    @State private var importingSingle = false
    @State private var importingBatch = false
    @State private var choosingImportSource = false
    @State private var pickingPhoto = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var photoLoadGeneration = 0
    @State private var photoLoading = false
    @State private var pendingRecordRestore: ThemedIconRecord?
    @State private var confirmRestoreAllIcons = false
    @State private var iconRestoreMode: IconThemeRestoreMode = .originalLayout
    @State private var alertFailure: String?
    @State private var alertToken = 0
    @State private var presentationGeneration = 0
    @State private var presentationPending = false

    public init(services: AppearanceServices?) {
        _layoutModel = State(initialValue: HomeLayoutModel(services: services))
        _iconModel = State(initialValue: IconThemeModel(services: services))
    }

    /// Photo load counts as busy: the chrome disables the content
    /// subtree, so no dialog/picker can open over the failure
    /// alert a slow load may still produce.
    private var modelBusy: Bool { layoutModel.busy || iconModel.busy || photoLoading }
    /// The 350ms source-dialog dismissal window counts as busy for
    /// the chrome/content, so no second cover/dialog can open and
    /// bury the dropped-presentation alert (stage 10). Internal
    /// guards use modelBusy so the pending presentation itself is
    /// not blocked by its own pending flag.
    private var busy: Bool { modelBusy || presentationPending }
    private var dirty: Bool { layoutModel.dirty || iconModel.dirty }

    private var canApply: Bool {
        let layoutReady = !layoutModel.dirty || layoutModel.canApply
        let iconReady = !iconModel.dirty || iconModel.canApply
        return dirty && layoutReady && iconReady && !busy
    }

    private var feedbackFailure: String? { layoutModel.failure ?? iconModel.failure ?? iconModel.importFailure }
    private var feedbackMessage: String? {
        feedbackFailure == nil ? (layoutModel.message ?? iconModel.message) : nil
    }

    /// Presenting a picker in the same runloop turn that dismisses
    /// the source dialog drops the presentation on iOS 17; wait for
    /// the dialog to finish dismissing, then re-check cover gating.
    private func mirrorFailure(_ failure: String) {
        if alertFailure == failure {
            alertToken &+= 1
        } else {
            alertFailure = failure
        }
    }

    private func presentAfterSourceDialog(_ present: @escaping @MainActor () -> Void) {
        // Generation token: a second tap, another cover, or leaving
        // the page during the delay invalidates this presentation
        // instead of colliding with whatever opened meanwhile.
        presentationGeneration += 1
        let generation = presentationGeneration
        presentationPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            // Superseded or page left: drop silently. A cover or
            // dialog that opened meanwhile gets the busy popup.
            guard generation == presentationGeneration else { return }
            presentationPending = false
            guard !importingSingle, !importingBatch, !pickingPhoto,
                  !choosingImportSource,
                  // A confirmation dialog opened during the delay
                  // would collide with the picker cover; drop the
                  // presentation instead of sticking a picker flag
                  // true-but-unpresented (stage 8).
                  !confirmRestoreOriginal, !confirmRestoreAllIcons,
                  pendingSnapshotRestore == nil,
                  pendingSnapshotDelete == nil,
                  pendingRecordRestore == nil
            else {
                iconModel.importPresentationDroppedWhileBusy()
                return
            }
            guard alertFailure == nil else {
                // The queued failure already explains why nothing
                // presented; a second generic alert would bury it.
                return
            }
            guard !modelBusy else {
                iconModel.importPresentationDroppedWhileBusy()
                return
            }
            present()
        }
    }

    public var body: some View {
        List {
            if layoutModel.authorized {
                layoutSection
                groupSection
                snapshotsSection
                IconThemeSection(
                    model: iconModel,
                    externallyBusy: layoutModel.busy || photoLoading,
                    restoreMode: $iconRestoreMode,
                    onImportSingle: {
                        // Cover gating: never open the source dialog
                        // over a pending failure alert or mid-operation.
                        guard !busy, alertFailure == nil else { return }
                        iconModel.beginImport()
                        choosingImportSource = true
                    },
                    onImportBatch: {
                        guard !busy, alertFailure == nil else { return }
                        iconModel.beginImport()
                        importingBatch = true
                    },
                    onRequestRestoreRecord: { pendingRecordRestore = $0 },
                    onRequestRestoreAll: { confirmRestoreAllIcons = true }
                )
            } else {
                AppearanceAuthorizationRow()
            }
        }
        .accessibilityIdentifier("module.detail.homeIcons")
        .navigationTitle("module.d5.home_icons")
        .navigationBarTitleDisplayMode(.inline)
        .appearanceChrome(
            busy: busy,
            dirty: dirty,
            canApply: canApply,
            failure: feedbackFailure,
            message: feedbackMessage,
            alertPending: alertFailure != nil,
            onApply: {
                Task {
                    if layoutModel.dirty {
                        await layoutModel.apply()
                        // Stop on the first failure: applying icons on top of
                        // a failed layout would compound a partial result,
                        // and only one failure can be shown at a time.
                        guard layoutModel.failure == nil else { return }
                    }
                    if iconModel.dirty { await iconModel.apply() }
                }
            },
            onDiscard: {
                layoutModel.discard()
                iconModel.discard()
            },
            onReload: {
                Task {
                    await layoutModel.load()
                    await iconModel.load()
                }
            }
        )
        .task {
            await layoutModel.load()
            await iconModel.load()
        }
        .onDisappear { iconModel.cancelBatchImport(); presentationGeneration += 1; presentationPending = false; photoLoadGeneration += 1; photoLoading = false; pickedPhoto = nil }
        // Per-source mirroring: a composite `a ?? b` failure masks a
        // fresh failure behind a stale one and re-alerts the stale
        // one when the fresh source succeeds. Unauthorized load
        // failures stay inline (AuthorizationRow already says it).
        .onChange(of: layoutModel.failureToken) { _, _ in
            if let failure = layoutModel.failure, layoutModel.authorized {
                mirrorFailure(failure)
            }
        }
        // Synchronous same-text re-failure (stage validation) has
        // no net failure change; the token still bumps.
        .onChange(of: iconModel.failureToken) { _, _ in
            if let failure = iconModel.failure, iconModel.authorized {
                mirrorFailure(failure)
            }
        }
        .onChange(of: iconModel.importFailureToken) { _, _ in
            if let failure = iconModel.importFailure { mirrorFailure(failure) }
        }
        .failureAlert(message: $alertFailure, token: alertToken)
        .task(id: layoutModel.poolScopeKey) {
            await layoutModel.refreshPoolQuietly()
        }
        .confirmationDialog(
            appearanceString("home_icons.import.source.title"),
            isPresented: $choosingImportSource,
            titleVisibility: .visible
        ) {
            Button(appearanceString("home_icons.import.source.photos")) {
                presentAfterSourceDialog { pickingPhoto = true }
            }
            .disabled(busy || alertFailure != nil)
            .accessibilityIdentifier("homeIcons.icon.importFromPhotos")
            Button(appearanceString("home_icons.import.source.files")) {
                presentAfterSourceDialog { importingSingle = true }
            }
            .disabled(busy || alertFailure != nil)
            .accessibilityIdentifier("homeIcons.icon.importFromFiles")
            Button(appearanceString("common.cancel"), role: .cancel) {}
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $pickedPhoto, matching: .images)
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            // Generation token: a slow load must not overwrite a
            // newer pick that already landed.
            photoLoadGeneration += 1
            let generation = photoLoadGeneration
            photoLoading = true
            Task { @MainActor in
                defer {
                    if generation == photoLoadGeneration {
                        photoLoading = false
                    }
                }
                do {
                    guard let file = try await item.loadTransferable(type: PickedPhotoFile.self) else {
                        throw AppearanceError.invalidIconImage
                    }
                    defer { try? FileManager.default.removeItem(at: file.url) }
                    guard generation == photoLoadGeneration else { return }
                    // Size checked on disk first: an oversize pick
                    // never enters memory at all, and the popup
                    // reports its true size.
                    guard let size = try FileManager.default.attributesOfItem(
                        atPath: file.url.path)[.size] as? Int
                    else { throw AppearanceError.invalidIconImage }
                    if size > IconThemeModel.maxIconBytes {
                        iconModel.importOversizedImage(actualBytes: size)
                        if generation == photoLoadGeneration {
                            pickedPhoto = nil
                        }
                        return
                    }
                    let handle = try FileHandle(forReadingFrom: file.url)
                    defer { try? handle.close() }
                    var data = Data()
                    while data.count <= IconThemeModel.maxIconBytes {
                        guard let chunk = try handle.read(
                            upToCount: IconThemeModel.maxIconBytes + 1 - data.count),
                            !chunk.isEmpty
                        else { break }
                        data.append(chunk)
                    }
                    guard generation == photoLoadGeneration else { return }
                    await iconModel.importSingleImageDataAsync(
                        name: appearanceString("home_icons.import.photo_name"),
                        data: data
                    )
                } catch is CancellationError {
                    // Picker/load cancelled; never alert.
                } catch {
                    guard generation == photoLoadGeneration else { return }
                    iconModel.importPhotoFailed(error)
                }
                if generation == photoLoadGeneration {
                    pickedPhoto = nil
                }
            }
        }
        .fileImporter(isPresented: $importingSingle, allowedContentTypes: [.png, .image]) { result in
            Task { await iconModel.importSingleImage(result) }
        }
        .fileImporter(isPresented: $importingBatch, allowedContentTypes: [.png], allowsMultipleSelection: true) { result in
            Task { await iconModel.importBatch(result) }
        }
        .confirmationDialog(
            appearanceString("home_icons.confirm_restore_original"),
            isPresented: $confirmRestoreOriginal,
            titleVisibility: .visible
        ) {
            Button(appearanceString("home_icons.action.restore_original"), role: .destructive) {
                Task { await layoutModel.restoreOriginal() }
            }
            Button(appearanceString("common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            appearanceString("home_icons.snapshot.confirm_restore", pendingSnapshotRestore?.name ?? ""),
            isPresented: Binding(
                get: { pendingSnapshotRestore != nil },
                set: { if !$0 { pendingSnapshotRestore = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(appearanceString("home_icons.action.restore_snapshot"), role: .destructive) {
                if let snapshot = pendingSnapshotRestore {
                    Task { await layoutModel.restoreSnapshot(snapshot.id) }
                }
                pendingSnapshotRestore = nil
            }
            Button(appearanceString("common.cancel"), role: .cancel) { pendingSnapshotRestore = nil }
        }
        .confirmationDialog(
            appearanceString("home_icons.snapshot.confirm_delete", pendingSnapshotDelete?.name ?? ""),
            isPresented: Binding(
                get: { pendingSnapshotDelete != nil },
                set: { if !$0 { pendingSnapshotDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(appearanceString("common.delete"), role: .destructive) {
                if let snapshot = pendingSnapshotDelete {
                    Task { await layoutModel.deleteSnapshot(snapshot.id) }
                }
                pendingSnapshotDelete = nil
            }
            Button(appearanceString("common.cancel"), role: .cancel) { pendingSnapshotDelete = nil }
        }
        .confirmationDialog(
            appearanceString("home_icons.icon.confirm_restore", pendingRecordRestore?.bundleID ?? ""),
            isPresented: Binding(
                get: { pendingRecordRestore != nil },
                set: { if !$0 { pendingRecordRestore = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(appearanceString("common.revert"), role: .destructive) {
                if let record = pendingRecordRestore {
                    Task { await iconModel.restore(record) }
                }
                pendingRecordRestore = nil
            }
            Button(appearanceString("common.cancel"), role: .cancel) { pendingRecordRestore = nil }
        }
        .confirmationDialog(
            appearanceString("home_icons.icon.confirm_restore_all", iconModel.records.count),
            isPresented: $confirmRestoreAllIcons,
            titleVisibility: .visible
        ) {
            Button(appearanceString("home_icons.action.restore_all_icons"), role: .destructive) {
                Task { await iconModel.restoreAll(mode: iconRestoreMode) }
            }
            Button(appearanceString("common.cancel"), role: .cancel) {}
        }
    }

    // MARK: Layout

    private var layoutSection: some View {
        Section("home_icons.section.layout") {
            if layoutModel.pages.isEmpty {
                Text("home_icons.empty.pages")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            ForEach(layoutModel.pages) { page in
                Button {
                    layoutModel.togglePage(page.index)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appearanceString("home_icons.page.title", page.index + 1))
                            Text(appearanceString(
                                "home_icons.page.summary",
                                page.looseApps.count,
                                page.folderCount,
                                page.widgetCount
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: layoutModel.draft.selectedPages.contains(page.index)
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(
                                layoutModel.draft.selectedPages.contains(page.index) ? Color.accentColor : .secondary
                            )
                    }
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.page.\(page.index)")
            }

            Picker("home_icons.mode", selection: Binding(
                get: { layoutModel.draft.mode },
                set: { layoutModel.setMode($0) }
            )) {
                ForEach(HomeLayoutMode.allCases) { mode in
                    Text(LocalizedStringKey(mode.titleKey)).tag(mode)
                }
            }
            .disabled(busy)
            .accessibilityIdentifier("homeIcons.mode")

            if layoutModel.draft.mode != .dissolve {
                Toggle("home_icons.preserve_folders", isOn: Binding(
                    get: { !layoutModel.draft.dissolveFolders },
                    set: { layoutModel.setDissolveFolders(!$0) }
                ))
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.preserveFolders")
            }

            LabeledContent("home_icons.folder_limit", value: "\(IconLayoutEngine.iconsPerFolderPage) / page")
            LabeledContent("home_icons.pool_count", value: "\(layoutModel.pool.count)")

            Button {
                Task { await layoutModel.preview() }
            } label: {
                Label("home_icons.action.preview_layout", systemImage: "square.grid.2x2")
            }
            .disabled(busy || layoutModel.draft.selectedPages.isEmpty)
            .accessibilityIdentifier("homeIcons.preview")

            ForEach(layoutModel.previewPages) { page in
                VStack(alignment: .leading, spacing: 2) {
                    Text(appearanceString("home_icons.preview.page", page.index + 1))
                        .font(.caption.weight(.semibold))
                    Text(appearanceString(
                        "home_icons.preview.summary",
                        page.looseApps.count,
                        page.folderCount,
                        page.folderAppCount,
                        page.widgetCount
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if let problem = layoutModel.selectionProblem ?? layoutModel.conservationProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(StatusTone.warning.foregroundColor)
                    .accessibilityIdentifier("homeIcons.problem")
            }

            Button(role: .destructive) {
                confirmRestoreOriginal = true
            } label: {
                Label("home_icons.action.restore_original", systemImage: "arrow.counterclockwise")
            }
            .disabled(busy || !layoutModel.hasOriginalBaseline)
            .accessibilityIdentifier("homeIcons.restoreOriginal")

            if !layoutModel.hasOriginalBaseline {
                Text("appearance.error.original_backup_missing")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("homeIcons.restoreOriginal.noBaseline")
            }

            if let digest = layoutModel.lastVerifiedDigest {
                LabeledContent("home_icons.verified_digest", value: HashFormatter.short(digest))
            }
        }
    }

    // MARK: Grouping

    @ViewBuilder
    private var groupSection: some View {
        if layoutModel.draft.mode == .group {
            Section("home_icons.section.group") {
                Picker("home_icons.group.strategy", selection: Binding(
                    get: { layoutModel.draft.groupStrategy },
                    set: { layoutModel.setGroupStrategy($0) }
                )) {
                    ForEach(HomeLayoutGroupStrategy.allCases) { strategy in
                        Text(LocalizedStringKey(strategy.titleKey)).tag(strategy)
                    }
                }
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.groupStrategy")

                Button {
                    Task { await layoutModel.generateGrouping() }
                } label: {
                    Label("home_icons.action.generate_groups", systemImage: "wand.and.stars")
                }
                .disabled(busy || layoutModel.draft.selectedPages.isEmpty)
                .accessibilityIdentifier("homeIcons.generateGroups")

                ForEach(layoutModel.draft.folders) { folder in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(folder.name).font(.subheadline.weight(.semibold))
                            Spacer()
                            Button(role: .destructive) {
                                layoutModel.removeFolder(folder.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("homeIcons.folder.remove.\(folder.id.uuidString)")
                        }
                        ForEach(folder.apps) { app in
                            HStack {
                                Text(app.displayName).font(.caption)
                                Spacer()
                                Button {
                                    layoutModel.moveAppToLoose(folderID: folder.id, appID: app.bundleID)
                                } label: {
                                    Image(systemName: "arrow.down.right.circle")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                if !layoutModel.draft.remainingLoose.isEmpty {
                    ForEach(layoutModel.draft.remainingLoose) { app in
                        HStack {
                            Text(app.displayName).font(.caption)
                            Spacer()
                            if !layoutModel.draft.folders.isEmpty {
                                Menu {
                                    ForEach(layoutModel.draft.folders) { folder in
                                        Button(folder.name) {
                                            layoutModel.moveLooseApp(app, toFolder: folder.id)
                                        }
                                    }
                                } label: {
                                    Image(systemName: "arrow.up.left.circle")
                                }
                                .accessibilityIdentifier("homeIcons.loose.move.\(app.bundleID)")
                            }
                        }
                    }
                }

                Button {
                    layoutModel.addFolder(name: appearanceString("home_icons.folder.default_name"))
                } label: {
                    Label("home_icons.action.add_folder", systemImage: "folder.badge.plus")
                }
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.addFolder")
            }
        }
    }

    // MARK: Snapshots

    private var snapshotsSection: some View {
        Section("home_icons.section.snapshots") {
            TextField("home_icons.snapshot.name", text: $snapshotName)
                .accessibilityIdentifier("homeIcons.snapshot.name")

            Button {
                Task {
                    await layoutModel.saveSnapshot(name: snapshotName)
                    if layoutModel.failure == nil { snapshotName = "" }
                }
            } label: {
                Label("home_icons.action.save_snapshot", systemImage: "tray.and.arrow.down")
            }
            .disabled(busy)
            .accessibilityIdentifier("homeIcons.snapshot.save")

            ForEach(layoutModel.snapshots) { snapshot in
                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.name)
                    Text(appearanceString("home_icons.snapshot.summary", snapshot.pageCount, snapshot.appCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button {
                            pendingSnapshotRestore = snapshot
                        } label: {
                            Label("home_icons.action.restore_snapshot", systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .accessibilityIdentifier("homeIcons.snapshot.restore.\(snapshot.id.uuidString)")

                        Button(role: .destructive) {
                            pendingSnapshotDelete = snapshot
                        } label: {
                            Label("common.delete", systemImage: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .accessibilityIdentifier("homeIcons.snapshot.delete.\(snapshot.id.uuidString)")
                    }
                }
            }
        }
    }
}

// MARK: - Icon Theme

private struct IconThemeSection: View {
    let model: IconThemeModel
    /// Layout operation in flight: opening an importer/dialog now
    /// would cover the layout-failure alert and stick its queue,
    /// so presentation controls wait for both models.
    let externallyBusy: Bool
    private var busy: Bool { model.busy || externallyBusy }
    @Binding var restoreMode: IconThemeRestoreMode
    let onImportSingle: () -> Void
    let onImportBatch: () -> Void
    let onRequestRestoreRecord: (ThemedIconRecord) -> Void
    let onRequestRestoreAll: () -> Void

    @State private var bundleID = ""
    @State private var displayName = ""

    var body: some View {
        Group {
            Section("home_icons.section.icon_override") {
                if !model.apps.isEmpty {
                    Picker("home_icons.icon.pick_app", selection: Binding(
                        get: { bundleID },
                        set: { newValue in
                            bundleID = newValue
                            if let app = model.apps.first(where: { $0.bundleID == newValue }) {
                                displayName = app.displayName
                            }
                        }
                    )) {
                        Text("home_icons.icon.pick_app.placeholder").tag("")
                        ForEach(model.apps) { app in
                            Text(app.displayName).tag(app.bundleID)
                        }
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("homeIcons.icon.appPicker")
                }

                TextField("home_icons.bundle_id", text: $bundleID)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("homeIcons.icon.bundleID")
                TextField("home_icons.display_name", text: $displayName)
                    .accessibilityIdentifier("homeIcons.icon.displayName")

                Picker("home_icons.original_icon", selection: Binding(
                    get: { model.draft.hideOriginal },
                    set: { model.draft.hideOriginal = $0 }
                )) {
                    Text("home_icons.original.hide_in_place").tag(true)
                    Text("home_icons.original.keep_last_page").tag(false)
                }
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.icon.hideOriginal")

                Button {
                    onImportSingle()
                } label: {
                    Label("home_icons.action.import_image", systemImage: "photo")
                }
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.icon.import")

                if let pendingImage = model.pendingImage {
                    HStack {
                        AppearanceThumbnail(data: pendingImage)
                        Text(model.pendingImageName).font(.caption)
                    }
                }

                Button {
                    model.stage(
                        bundleID: bundleID,
                        title: displayName,
                        iconPNG: model.pendingImage ?? Data()
                    )
                    if model.failure == nil {
                        bundleID = ""
                        displayName = ""
                        model.clearPendingImage()
                    }
                } label: {
                    Label("home_icons.action.stage_icon", systemImage: "plus.circle")
                }
                .disabled(busy || model.pendingImage == nil || bundleID.isEmpty || displayName.isEmpty)
                .accessibilityIdentifier("homeIcons.icon.stage")

                Button {
                    onImportBatch()
                } label: {
                    Label("home_icons.action.import_batch", systemImage: "square.stack.3d.up")
                }
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.icon.importBatch")

                if model.batchTotalCount > 0 {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(appearanceString(
                            "home_icons.import.batch_progress",
                            model.batchDoneCount, model.batchTotalCount))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("homeIcons.icon.batchProgress")
                }
                if !model.unmatchedNames.isEmpty {
                    Label(
                        appearanceString(
                            "home_icons.icon.unmatched",
                            model.unmatchedNames.prefix(20).joined(separator: ", ")
                                + (model.unmatchedNames.count > 20
                                    ? " … (+\(model.unmatchedNames.count - 20))"
                                    : "")
                        ),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.footnote)
                    .foregroundStyle(StatusTone.warning.foregroundColor)
                }
                if let importFailure = model.importFailure {
                    Label(importFailure, systemImage: "xmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(StatusTone.critical.foregroundColor)
                }
            }

            Section("home_icons.section.icon_draft") {
                if model.draft.items.isEmpty {
                    Text("home_icons.icon.empty_draft")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.draft.items) { item in
                    HStack {
                        AppearanceThumbnail(data: item.iconPNG, size: 40)
                        VStack(alignment: .leading) {
                            TextField(
                                "home_icons.display_name",
                                text: Binding(
                                    get: {
                                        model.draft.items.first(where: { $0.bundleID == item.bundleID })?.title
                                            ?? item.title
                                    },
                                    set: { model.rename(item, to: $0) }
                                )
                            )
                            .disabled(busy)
                            .accessibilityIdentifier("homeIcons.icon.draftTitle.\(item.bundleID)")
                            Text(item.bundleID).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            model.removeDraftItem(item)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("homeIcons.icon.draftRemove.\(item.bundleID)")
                    }
                }
                if let problem = model.draftProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(StatusTone.warning.foregroundColor)
                        .accessibilityIdentifier("homeIcons.icon.draftProblem")
                }
            }

            Section("home_icons.section.icon_records") {
                if model.records.isEmpty {
                    Text("home_icons.icon.empty_records")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.records) { record in
                    HStack {
                        AppearanceThumbnail(data: model.thumbnails[record.id], size: 40)
                        VStack(alignment: .leading) {
                            Text(record.title)
                            Text(record.bundleID).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            onRequestRestoreRecord(record)
                        } label: {
                            Label("common.revert", systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .accessibilityIdentifier("homeIcons.icon.restore.\(record.bundleID)")
                    }
                }

                Picker("home_icons.icon.restore_mode", selection: $restoreMode) {
                    Text("home_icons.icon.restore_mode.original").tag(IconThemeRestoreMode.originalLayout)
                    Text("home_icons.icon.restore_mode.preserve").tag(IconThemeRestoreMode.removeClipsPreservingCurrentLayout)
                }
                .disabled(busy)
                .accessibilityIdentifier("homeIcons.icon.restoreMode")

                Button(role: .destructive) {
                    onRequestRestoreAll()
                } label: {
                    Label("home_icons.action.restore_all_icons", systemImage: "arrow.counterclockwise")
                }
                .disabled(
                    busy || model.records.isEmpty
                        || (restoreMode == .originalLayout && !model.hasOriginalBackup)
                )
                .accessibilityIdentifier("homeIcons.icon.restoreAll")

                if restoreMode == .originalLayout && !model.hasOriginalBackup {
                    Text("appearance.error.original_backup_missing")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("homeIcons.icon.restoreAll.noBackup")
                }

                if let partial = model.partialFailure {
                    Label(partial, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(StatusTone.critical.foregroundColor)
                        .accessibilityIdentifier("homeIcons.icon.partial")
                }
            }
        }
    }
}
