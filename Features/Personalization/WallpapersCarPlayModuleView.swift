import SwiftUI
import UniformTypeIdentifiers

// MARK: - Wallpapers & CarPlay

public struct WallpapersCarPlayModuleView: View {
    @State private var packageModel: WallpaperPackageModel
    @State private var videoModel: WallpaperVideoModel
    @State private var carPlayModel: CarPlayModel

    @State private var importingPack = false
    @State private var importingVideo = false
    @State private var importingSlotImage = false
    @State private var importFailure: String?
    @State private var pendingPackApply: WallpaperPack?
    @State private var pendingDelete: WallpaperPack?
    @State private var pendingUninstall: WallpaperPack?
    @State private var confirmRestoreWallpapers = false
    @State private var confirmRestoreAllSlots = false
    @State private var pendingSlotRestore: String?
    @State private var alertFailure: String?
    @State private var alertToken = 0
    /// Importer copy phase before the model turns busy: controls
    /// stay disabled so no dialog opens over the copy failure.
    @State private var importCopying = false

    public init(services: AppearanceServices?) {
        _packageModel = State(initialValue: WallpaperPackageModel(services: services))
        _videoModel = State(initialValue: WallpaperVideoModel(services: services))
        _carPlayModel = State(initialValue: CarPlayModel(services: services))
    }

    private var busy: Bool { importCopying || packageModel.busy || videoModel.busy || carPlayModel.busy }

    private var dirty: Bool { videoModel.dirty || carPlayModel.dirty }

    private var canApply: Bool {
        let videoReady = !videoModel.dirty || videoModel.canGenerate
        let carPlayReady = !carPlayModel.dirty || carPlayModel.canApply
        return dirty && videoReady && carPlayReady && !busy
    }

    private var feedbackFailure: String? {
        importFailure ?? packageModel.failure ?? videoModel.failure ?? carPlayModel.failure
    }

    private var feedbackMessage: String? {
        feedbackFailure == nil
            ? (carPlayModel.message ?? videoModel.message ?? packageModel.message)
            : nil
    }

    private func mirrorFailure(_ failure: String) {
        if alertFailure == failure {
            alertToken &+= 1
        } else {
            alertFailure = failure
        }
    }

    public var body: some View {
        List {
            if packageModel.authorized {
                packSection
                videoSection
                carPlaySection
            } else {
                // No privileged access (e.g. simulator / partial grant):
                // the module stays reachable and shows what it manages
                // plus the unavailable state, instead of an empty page.
                summarySection
                AppearanceAuthorizationRow(identifier: "wallpapers.unavailable")
            }
        }
        .accessibilityIdentifier("module.detail.wallpapersCarPlay")
        .navigationTitle("module.d6.wallpapers_carplay")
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
                    if videoModel.dirty {
                        await videoModel.generateAndApply()
                        // Stop on the first failure instead of applying
                        // CarPlay on top of a failed video half.
                        guard videoModel.failure == nil else { return }
                        importFailure = nil
                        // The generated/applied pack must appear in the list.
                        await packageModel.load()
                    }
                    if carPlayModel.dirty {
                        await carPlayModel.apply()
                        if carPlayModel.failure == nil { importFailure = nil }
                    }
                }
            },
            onDiscard: {
                videoModel.discard()
                carPlayModel.discard()
                importFailure = nil
            },
            onReload: {
                Task {
                    await packageModel.load()
                    await videoModel.load()
                    await carPlayModel.load()
                    if packageModel.failure == nil,
                       videoModel.failure == nil,
                       carPlayModel.failure == nil {
                        importFailure = nil
                    }
                }
            }
        )
        .task {
            await packageModel.load()
            await videoModel.load()
            await carPlayModel.load()
        }
        // Per-source mirroring (see HomeIcons): composite failures
        // mask fresh failures behind stale ones. Unauthorized load
        // failures stay inline.
        .onChange(of: importFailure) { _, failure in
            if let failure { mirrorFailure(failure) }
        }
        .onChange(of: packageModel.failureToken) { _, _ in
            if let failure = packageModel.failure, packageModel.authorized {
                mirrorFailure(failure)
            }
        }
        .onChange(of: videoModel.failureToken) { _, _ in
            if let failure = videoModel.failure, videoModel.authorized {
                mirrorFailure(failure)
            }
        }
        .onChange(of: carPlayModel.failureToken) { _, _ in
            if let failure = carPlayModel.failure, carPlayModel.authorized {
                mirrorFailure(failure)
            }
        }
        .failureAlert(message: $alertFailure, token: alertToken)
        .fileImporter(isPresented: $importingPack, allowedContentTypes: [.zip, .data]) { result in
            importFailure = nil
            importCopying = true
            Task {
                defer { importCopying = false }
                guard let services = packageModel.services else { return }
                do {
                    let directory = services.storageDirectory
                        .appendingPathComponent("Imports", isDirectory: true)
                    let picked = try result.get()
                    let copied = try await Task.detached(priority: .userInitiated) {
                        try appearanceCopyPickedFile(
                            .success(picked),
                            into: directory,
                            limit: CustomizationFiles.maximumFile
                        )
                    }.value
                    defer { try? FileManager().removeItem(at: copied) }
                    await packageModel.importArchive(at: copied)
                    importFailure = packageModel.failure
                } catch {
                    if !isUserCancelledError(error) {
                        importFailure = appearanceErrorText(error)
                    }
                }
            }
        }
        .fileImporter(isPresented: $importingVideo, allowedContentTypes: [.movie, .video], allowsMultipleSelection: true) { result in
            importFailure = nil
            importCopying = true
            Task {
                defer { importCopying = false }
                guard let services = packageModel.services else { return }
                do {
                    let directory = services.storageDirectory
                        .appendingPathComponent("VideoImports", isDirectory: true)
                    let picked = try result.get()
                    let copied = try await Task.detached(priority: .userInitiated) {
                        try appearanceCopyPickedFiles(
                            .success(picked),
                            into: directory,
                            limit: CustomizationFiles.maximumFile,
                            maxCount: WallpaperVideoBounds.maxVideosPerBatch,
                            maxTotalBytes: CustomizationFiles.maximumTotal
                        )
                    }.value
                    await videoModel.addClips(copied)
                    importFailure = videoModel.failure
                } catch {
                    if !isUserCancelledError(error) {
                        importFailure = appearanceErrorText(error)
                    }
                }
            }
        }
        .fileImporter(isPresented: $importingSlotImage, allowedContentTypes: [.image]) { result in
            importFailure = nil
            importCopying = true
            Task {
                defer { importCopying = false }
                do {
                    let url = try result.get()
                    let (name, data) = try await Task.detached(priority: .userInitiated) {
                        try appearanceReadPickedData(.success(url), limit: 24 * 1024 * 1024)
                    }.value
                    carPlayModel.setImage(data, name: name)
                    importFailure = nil
                } catch {
                    if !isUserCancelledError(error) {
                        importFailure = appearanceErrorText(error)
                    }
                }
            }
        }
        .confirmationDialog(
            appearanceString("wallpapers.pack.confirm_apply", pendingPackApply?.name ?? ""),
            isPresented: Binding(get: { pendingPackApply != nil }, set: { if !$0 { pendingPackApply = nil } }),
            titleVisibility: .visible
        ) {
            Button(appearanceString("wallpapers.action.apply"), role: .destructive) {
                if let pack = pendingPackApply {
                    Task {
                        await packageModel.apply(pack)
                        if packageModel.failure == nil { importFailure = nil }
                    }
                }
                pendingPackApply = nil
            }
            Button(appearanceString("common.cancel"), role: .cancel) { pendingPackApply = nil }
        }
        .confirmationDialog(
            appearanceString("wallpapers.pack.confirm_delete", pendingDelete?.name ?? ""),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button(appearanceString("wallpapers.action.delete_local"), role: .destructive) {
                if let pack = pendingDelete {
                    Task {
                        await packageModel.deleteLocal(pack)
                        if packageModel.failure == nil { importFailure = nil }
                    }
                }
                pendingDelete = nil
            }
            Button(appearanceString("common.cancel"), role: .cancel) { pendingDelete = nil }
        }
        .confirmationDialog(
            appearanceString("wallpapers.pack.confirm_uninstall", pendingUninstall?.name ?? "", pendingUninstall?.installations.count ?? 0),
            isPresented: Binding(get: { pendingUninstall != nil }, set: { if !$0 { pendingUninstall = nil } }),
            titleVisibility: .visible
        ) {
            Button(appearanceString("wallpapers.action.uninstall"), role: .destructive) {
                if let pack = pendingUninstall {
                    Task {
                        await packageModel.uninstall(pack)
                        if packageModel.failure == nil { importFailure = nil }
                    }
                }
                pendingUninstall = nil
            }
            Button(appearanceString("common.cancel"), role: .cancel) { pendingUninstall = nil }
        }
        .confirmationDialog(
            appearanceString("wallpapers.confirm_restore_original"),
            isPresented: $confirmRestoreWallpapers,
            titleVisibility: .visible
        ) {
            Button(appearanceString("wallpapers.action.restore_original"), role: .destructive) {
                Task {
                    await packageModel.restoreOriginal()
                    if packageModel.failure == nil { importFailure = nil }
                }
            }
            Button(appearanceString("common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            appearanceString("wallpapers.carplay.confirm_restore_all", carPlayModel.slots.filter(\.hasBackup).count),
            isPresented: $confirmRestoreAllSlots,
            titleVisibility: .visible
        ) {
            Button(appearanceString("wallpapers.carplay.action.restore_all"), role: .destructive) {
                Task {
                    await carPlayModel.restoreAll()
                    if carPlayModel.failure == nil { importFailure = nil }
                }
            }
            Button(appearanceString("common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            appearanceString("wallpapers.carplay.confirm_restore_slot", pendingSlotRestore ?? ""),
            isPresented: Binding(get: { pendingSlotRestore != nil }, set: { if !$0 { pendingSlotRestore = nil } }),
            titleVisibility: .visible
        ) {
            Button(appearanceString("wallpapers.carplay.action.restore_slot"), role: .destructive) {
                if let name = pendingSlotRestore {
                    Task {
                        await carPlayModel.restoreSlot(name)
                        if carPlayModel.failure == nil { importFailure = nil }
                    }
                }
                pendingSlotRestore = nil
            }
            Button(appearanceString("common.cancel"), role: .cancel) { pendingSlotRestore = nil }
        }
    }

    // MARK: Summary (unauthorized)

    private var summarySection: some View {
        Section("module.d6.wallpapers_carplay") {
            Text("module.d6.wallpapers_carplay.subtitle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("wallpapers.summary")
            LabeledContent("wallpapers.section.packs", value: "\(packageModel.packs.count)")
            LabeledContent("wallpapers.section.video", value: "\(videoModel.draft.clips.count)")
            LabeledContent("wallpapers.carplay.slots", value: "\(carPlayModel.slots.count)")
        }
    }

    // MARK: Packs

    private var packSection: some View {
        Section("wallpapers.section.packs") {
            LabeledContent("wallpapers.pack_limit", value: ByteFormatter.format(Int64(CustomizationFiles.maximumFile)))
            LabeledContent("wallpapers.total_limit", value: ByteFormatter.format(Int64(CustomizationFiles.maximumTotal)))

            Button {
                importingPack = true
            } label: {
                Label("wallpapers.action.import_pack", systemImage: "square.and.arrow.down")
            }
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.importPack")

            if packageModel.packs.isEmpty {
                Text("wallpapers.pack.empty")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            ForEach(packageModel.packs) { pack in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        AppearanceThumbnail(data: packageModel.previews[pack.id], size: 44)
                        VStack(alignment: .leading) {
                            Text(pack.name)
                            Text(appearanceString(
                                "wallpapers.pack.summary",
                                pack.descriptors.count,
                                pack.installations.count
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button {
                            pendingPackApply = pack
                        } label: {
                            Label("wallpapers.action.apply", systemImage: "iphone.and.arrow.forward")
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .accessibilityIdentifier("wallpapers.pack.apply.\(pack.id.uuidString)")

                        Button(role: .destructive) {
                            pendingDelete = pack
                        } label: {
                            Label("wallpapers.action.delete_local", systemImage: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .accessibilityIdentifier("wallpapers.pack.delete.\(pack.id.uuidString)")

                        if pack.isApplied {
                            Button(role: .destructive) {
                                pendingUninstall = pack
                            } label: {
                                Label("wallpapers.action.uninstall", systemImage: "xmark.bin")
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                            .accessibilityIdentifier("wallpapers.pack.uninstall.\(pack.id.uuidString)")
                        }
                    }
                }
            }

            Button(role: .destructive) {
                confirmRestoreWallpapers = true
            } label: {
                Label("wallpapers.action.restore_original", systemImage: "arrow.counterclockwise")
            }
            .disabled(busy || !packageModel.restorable)
            .accessibilityIdentifier("wallpapers.restoreOriginal")
        }
    }

    // MARK: Video

    private var videoSection: some View {
        Section("wallpapers.section.video") {
            Picker("wallpapers.loop_mode", selection: Binding(
                get: { videoModel.draft.autoReverses },
                set: { videoModel.draft.autoReverses = $0 }
            )) {
                Text("wallpapers.loop.one_way").tag(false)
                Text("wallpapers.loop.boomerang").tag(true)
            }
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.video.loopMode")

            Toggle("wallpapers.video.extend_limit", isOn: Binding(
                get: { videoModel.draft.ignoreTwelveSecondLimit },
                set: { videoModel.draft.ignoreTwelveSecondLimit = $0 }
            ))
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.video.extendLimit")

            LabeledContent(
                "wallpapers.max_clip",
                value: appearanceString("wallpapers.video.limit_value", videoModel.bounds.effectiveMaxDuration)
            )
            LabeledContent("wallpapers.video.clip_limit", value: "\(WallpaperVideoBounds.maxVideosPerBatch)")

            TextField("wallpapers.video.name", text: Binding(
                get: { videoModel.draft.name },
                set: { videoModel.draft.name = $0 }
            ))
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.video.name")

            Button {
                // Clear at presentation so a repeated identical
                // failure re-alerts (same-turn nil-then-set coalesces).
                importFailure = nil
                importingVideo = true
            } label: {
                Label("wallpapers.video.action.import", systemImage: "film")
            }
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.video.import")

            ForEach(videoModel.draft.clips) { clip in
                HStack {
                    VStack(alignment: .leading) {
                        Text(clip.url.lastPathComponent)
                        Text(appearanceString("wallpapers.video.duration", clip.duration))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        videoModel.removeClip(clip)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("wallpapers.video.remove.\(clip.url.lastPathComponent)")
                }
            }

            if let progress = videoModel.progress {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
            }

            Button {
                Task {
                    await videoModel.generate()
                    if videoModel.failure == nil {
                        importFailure = nil
                        await packageModel.load()
                    }
                }
            } label: {
                Label("wallpapers.video.action.generate", systemImage: "gearshape.2")
            }
            .disabled(!videoModel.canGenerate || busy)
            .accessibilityIdentifier("wallpapers.video.generate")
        }
    }

    // MARK: CarPlay

    private var carPlaySection: some View {
        Section("wallpapers.section.carplay") {
            LabeledContent("wallpapers.carplay.slots", value: "\(carPlayModel.slots.count)")

            if carPlayModel.loaded && carPlayModel.slots.isEmpty && carPlayModel.failure == nil {
                Text("wallpapers.carplay.empty")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("wallpapers.carplay.empty")
            }

            Button {
                Task {
                    await carPlayModel.rescan()
                    if carPlayModel.failure == nil { importFailure = nil }
                }
            } label: {
                Label("wallpapers.action.scan_slots", systemImage: "car.fill")
            }
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.carplay.scan")

            Picker("wallpapers.carplay.pixel_format", selection: Binding(
                get: { carPlayModel.draft.order },
                set: { carPlayModel.draft.order = $0 }
            )) {
                ForEach(CarPlayChannelOrder.allCases) { order in
                    Text(order.label).tag(order)
                }
            }
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.carplay.order")

            Picker("wallpapers.carplay.scope", selection: Binding(
                get: { carPlayModel.draft.scope },
                set: { carPlayModel.draft.scope = $0 }
            )) {
                ForEach(CarPlayScopeSelection.allCases) { scope in
                    Text(LocalizedStringKey(scope.titleKey)).tag(scope)
                }
            }
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.carplay.scope")

            if carPlayModel.draft.scope == .single {
                Picker("wallpapers.carplay.single_slot", selection: Binding(
                    get: { carPlayModel.draft.singleSlotFileName },
                    set: { carPlayModel.draft.singleSlotFileName = $0 }
                )) {
                    Text("wallpapers.carplay.select_slot").tag("")
                    ForEach(carPlayModel.slots) { slot in
                        Text(slot.fileName).tag(slot.fileName)
                    }
                }
                .disabled(busy)
                .accessibilityIdentifier("wallpapers.carplay.singleSlot")
            }

            Button {
                importFailure = nil
                importingSlotImage = true
            } label: {
                Label("wallpapers.carplay.action.import_image", systemImage: "photo")
            }
            .disabled(busy)
            .accessibilityIdentifier("wallpapers.carplay.import")

            if let data = carPlayModel.draft.imageData {
                HStack {
                    AppearanceThumbnail(data: data, size: 44)
                    Text(carPlayModel.draft.imageName).font(.caption)
                }
            }

            Button {
                Task {
                    await carPlayModel.previewAllTargets()
                    if carPlayModel.failure == nil { importFailure = nil }
                }
            } label: {
                Label("wallpapers.carplay.action.preview", systemImage: "eye")
            }
            // Empty targets = plain empty state already on screen;
            // preview must not red-popup like the gated Apply.
            .disabled(busy || carPlayModel.draft.imageData == nil
                      || carPlayModel.targetSlots.isEmpty)
            .accessibilityIdentifier("wallpapers.carplay.preview")

            ForEach(carPlayModel.slots) { slot in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        AppearanceThumbnail(data: carPlayModel.previews[slot.fileName], size: 40)
                        VStack(alignment: .leading) {
                            Text(slot.fileName)
                            Text(appearanceString(
                                "wallpapers.carplay.slot.summary",
                                slot.appearance.rawValue,
                                slot.width ?? 0,
                                slot.height ?? 0,
                                ByteFormatter.format(Int64(slot.bytes))
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button {
                            Task {
                                await carPlayModel.preview(slotFileName: slot.fileName)
                                if carPlayModel.failure == nil { importFailure = nil }
                            }
                        } label: {
                            Label("wallpapers.carplay.action.preview_slot", systemImage: "eye")
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy || carPlayModel.draft.imageData == nil)
                        .accessibilityIdentifier("wallpapers.carplay.previewSlot.\(slot.fileName)")

                        if slot.hasBackup {
                            Button(role: .destructive) {
                                pendingSlotRestore = slot.fileName
                            } label: {
                                Label("wallpapers.carplay.action.restore_slot", systemImage: "arrow.uturn.backward")
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                            .accessibilityIdentifier("wallpapers.carplay.restoreSlot.\(slot.fileName)")
                        }
                    }
                }
            }

            Button(role: .destructive) {
                confirmRestoreAllSlots = true
            } label: {
                Label("wallpapers.carplay.action.restore_all", systemImage: "arrow.counterclockwise")
            }
            .disabled(busy || !carPlayModel.slots.contains(where: \.hasBackup))
            .accessibilityIdentifier("wallpapers.carplay.restoreAll")
        }
    }
}
