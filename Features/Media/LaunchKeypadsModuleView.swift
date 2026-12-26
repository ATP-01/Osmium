// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Practical Launch & Keypads page.
///
/// Sections: Launch Artwork · Passcode Keypad · Dialer Keypad.
/// Every control stages a page-local draft; only the top-right Apply writes.
public struct LaunchKeypadsModuleView: View {
    @State private var model: LaunchKeypadsViewModel

    @State private var importingFile = false
    @State private var importGeneration = 0
    @State private var alertFailure: String?
    @State private var isImportingArtwork = false
    @State private var isImportingPasscodeDigit = false
    @State private var isImportingDialerKey = false
    @State private var isImportingDialerTheme = false
    @State private var pendingDigit: Int?
    @State private var pendingDialerKey: DialerKeyID?
    @State private var artworkExportURL: URL?
    @State private var isExportingArtwork = false

    public init(model: LaunchKeypadsViewModel) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        Form {
            Section {
                MediaAuthorizationBanner(state: model.authorization)
            }

            Section {
                MediaDraftSummaryRow(
                    pendingCount: model.pendingDraftCount,
                    canApply: model.canApply,
                    isApplying: model.isApplying || importingFile,
                    applyWillLightUp: model.canTouchPrivateTargets,
                    onDiscard: { model.discardAllDrafts() }
                )
            }

            if let errorMessage = model.errorMessage {
                Section("common.error") {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("media.errorMessage")
                }
            }

            if let result = model.lastApplyResult {
                Section("media.apply.section_result") {
                    MediaApplyResultView(result: result)
                }
            }

            launchArtworkSection
            passcodeSection
            dialerSection
        }
        .accessibilityIdentifier("module.detail.launchKeypads")
        .disabled(importingFile)
        .onChange(of: model.errorToken) { _, _ in
            let message = model.errorMessage
            // Failure popup, not only the inline section at the top:
            // importing from a lower section must not fail silently.
            // Delayed past picker dismissal so the alert is not
            // swallowed by the dismissing cover (stage 15).
            guard let message else { return }
            // Token-driven: same-text repeats re-alert; clear in a
            // prior turn only when nothing is queued/presented is
            // handled by the queue's own delay (stage 17). Assign
            // a nonce-suffixed copy is avoided; instead force a
            // change by clearing only if identical and idle.
            if alertFailure == message {
                alertFailure = nil
                Task { @MainActor in alertFailure = message }
            } else {
                alertFailure = message
            }
        }
        .failureAlert(message: $alertFailure)
        .onDisappear { importGeneration += 1 }
        .navigationTitle("module.d8.launch_keypads")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await model.apply() }
                } label: {
                    if model.isApplying {
                        ProgressView()
                    } else {
                        Text("media.action.apply")
                    }
                }
                .fontWeight(.semibold)
                .disabled(!model.canApply || importingFile || alertFailure != nil)
                .accessibilityIdentifier("media.applyButton")
            }
        }
        .task {
            await model.loadInitialState()
        }
        .fileImporter(
            isPresented: $isImportingArtwork,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            handleArtworkImport(result)
        }
        .fileImporter(
            isPresented: $isImportingPasscodeDigit,
            allowedContentTypes: [.png, .jpeg],
            allowsMultipleSelection: false
        ) { result in
            handlePasscodeDigitImport(result)
        }
        .fileImporter(
            isPresented: $isImportingDialerKey,
            allowedContentTypes: [.png],
            allowsMultipleSelection: false
        ) { result in
            handleDialerKeyImport(result)
        }
        .fileImporter(
            isPresented: $isImportingDialerTheme,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            handleDialerThemeImport(result)
        }
        .sheet(isPresented: $isExportingArtwork) {
            if let artworkExportURL {
                MediaShareSheet(url: artworkExportURL)
            }
        }
    }

    // MARK: - Launch Artwork

    @ViewBuilder
    private var launchArtworkSection: some View {
        Section {
            if !model.canTouchPrivateTargets {
                MediaUnavailableRow(
                    reason: model.authorization.rootReason
                        ?? NSLocalizedString("media.authorization.root_missing", comment: "")
                )
            } else {
                Picker("media.launch.target_app", selection: appSelectionBinding) {
                    ForEach(model.apps) { app in
                        Text(app.name).tag(Optional(app.id))
                    }
                }
                .accessibilityIdentifier("launch.appPicker")

                Button {
                    Task { await model.inspectArtwork() }
                } label: {
                    if model.isLoadingArtwork {
                        ProgressView()
                    } else {
                        Label("media.launch.action.inspect", systemImage: "photo.on.rectangle")
                    }
                }
                .disabled(model.isLoadingArtwork || model.selectedApp == nil)
                .accessibilityIdentifier("launch.inspectButton")

                if let state = model.artworkState {
                    LaunchArtworkStateView(state: state)

                    Button {
                        Task { await exportArtwork() }
                    } label: {
                        Label("media.launch.action.export", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("launch.exportButton")

                    if state.canRestore {
                        Button {
                            model.stageArtworkRestore()
                        } label: {
                            Label("media.launch.action.stage_restore", systemImage: "arrow.uturn.backward")
                        }
                        .accessibilityIdentifier("launch.stageRestoreButton")
                    }
                } else if !model.isLoadingArtwork {
                    Text("media.launch.no_state")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Button {
                    isImportingArtwork = true
                } label: {
                    Label("media.launch.action.import_photo", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("launch.importPhotoButton")

                if model.artworkDraft.hasPendingWork {
                    VStack(alignment: .leading, spacing: 4) {
                        switch model.artworkDraft.action {
                        case .apply:
                            if let imported = model.artworkDraft.imported {
                                Text(
                                    String(
                                        format: NSLocalizedString("media.launch.staged_photo", comment: ""),
                                        imported.fileName,
                                        ByteFormatter.format(Int64(imported.byteCount))
                                    )
                                )
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)

                                if let image = MediaImagePreview.image(from: imported.data) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(maxHeight: 120)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .accessibilityIdentifier("launch.stagedPreview")
                                }
                            }
                        case .restore:
                            Text("media.launch.staged_restore")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        case .none:
                            EmptyView()
                        }

                        Button(role: .destructive) {
                            model.discardArtworkDraft()
                        } label: {
                            Label("media.draft.discard", systemImage: "xmark.circle")
                        }
                        .accessibilityIdentifier("launch.discardDraftButton")
                    }
                }
            }
        } header: {
            Text("launch_keypads.section.launch_images")
        } footer: {
            Text("launch_keypads.batch_limit")
        }
    }

    // MARK: - Passcode Keypad

    @ViewBuilder
    private var passcodeSection: some View {
        Section {
            if !model.canTouchPrivateTargets {
                MediaUnavailableRow(
                    reason: model.authorization.rootReason
                        ?? NSLocalizedString("media.authorization.root_missing", comment: "")
                )
            } else {
                Button {
                    Task { await model.inspectPasscodeKeypad() }
                } label: {
                    if model.isLoadingPasscode {
                        ProgressView()
                    } else {
                        Label("media.keypads.action.inspect_passcode", systemImage: "number.square")
                    }
                }
                .disabled(model.isLoadingPasscode)
                .accessibilityIdentifier("passcode.inspectButton")

                if let snapshot = model.passcodeSnapshot {
                    LabeledContent("media.keypads.passcode_directories", value: "\(snapshot.directories.count)")
                    LabeledContent("media.keypads.passcode_targets", value: "\(snapshot.targetCount)")
                    LabeledContent("media.keypads.passcode_sets", value: "\(snapshot.setCount)")
                    LabeledContent("media.keypads.passcode_backup") {
                        Text(snapshot.hasBackup ? presentText : absentText)
                            .foregroundStyle(.secondary)
                    }
                    if !snapshot.issues.isEmpty {
                        ForEach(snapshot.issues, id: \.self) { issue in
                            Text(issue)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                ForEach(0..<10, id: \.self) { digit in
                    PasscodeDigitRow(
                        digit: digit,
                        data: model.passcodeDraft.digits[digit],
                        onImport: {
                            pendingDigit = digit
                            isImportingPasscodeDigit = true
                        },
                        onClear: {
                            model.setPasscodeDigit(digit, data: nil)
                        }
                    )
                }

                Toggle(
                    "media.keypads.stage_passcode_restore",
                    isOn: Binding(
                        get: { model.passcodeDraft.restore },
                        set: { model.setPasscodeRestore($0) }
                    )
                )
                .accessibilityIdentifier("passcode.restoreToggle")

                if model.passcodeDraft.hasPendingWork {
                    Button(role: .destructive) {
                        model.discardPasscodeDraft()
                    } label: {
                        Label("media.draft.discard", systemImage: "xmark.circle")
                    }
                    .accessibilityIdentifier("passcode.discardButton")
                }
            }
        } header: {
            Text("launch_keypads.section.passcode")
        } footer: {
            Text("launch_keypads.passcode_validation")
        }
    }

    // MARK: - Dialer Keypad

    @ViewBuilder
    private var dialerSection: some View {
        Section {
            if !model.canTouchPrivateTargets {
                MediaUnavailableRow(
                    reason: model.authorization.rootReason
                        ?? NSLocalizedString("media.authorization.root_missing", comment: "")
                )
            } else {
                Picker("media.keypads.dialer_appearance", selection: dialerAppearanceBinding) {
                    Text("media.keypads.appearance.light").tag(DialerAppearanceStyle.light)
                    Text("media.keypads.appearance.dark").tag(DialerAppearanceStyle.dark)
                }
                .accessibilityIdentifier("dialer.appearancePicker")

                Button {
                    Task { await model.loadDialerKeysFromDevice() }
                } label: {
                    if model.isLoadingDialer {
                        ProgressView()
                    } else {
                        Label("media.keypads.action.load_device_keys", systemImage: "number.circle")
                    }
                }
                .disabled(model.isLoadingDialer)
                .accessibilityIdentifier("dialer.loadDeviceKeysButton")

                Button {
                    isImportingDialerTheme = true
                } label: {
                    Label("media.keypads.action.import_theme", systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("dialer.importThemeButton")

                Picker("launch_keypads.button_size", selection: dialerSizeBinding) {
                    Text("launch_keypads.size.original").tag(DialerKeySize.defaultSize)
                    Text("media.keypads.size.150").tag(DialerKeySize.small)
                    Text("media.keypads.size.205").tag(DialerKeySize.medium)
                    Text("media.keypads.size.225").tag(DialerKeySize.large)
                    Text("common.custom").tag(DialerKeySize.custom)
                }
                .accessibilityIdentifier("dialer.sizePicker")

                if model.dialerDraft.size == .custom {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("media.keypads.custom_width")
                            Spacer()
                            Text(verbatim: "\(Int(model.dialerDraft.customWidth)) pt")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: Binding(
                                get: { model.dialerDraft.customWidth },
                                set: { model.dialerDraft.customWidth = $0 }
                            ),
                            in: Double(DialerKeySizeLimits.min)...Double(DialerKeySizeLimits.max),
                            step: 5
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("media.keypads.custom_height")
                            Spacer()
                            Text(verbatim: "\(Int(model.dialerDraft.customHeight)) pt")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: Binding(
                                get: { model.dialerDraft.customHeight },
                                set: { model.dialerDraft.customHeight = $0 }
                            ),
                            in: Double(DialerKeySizeLimits.min)...Double(DialerKeySizeLimits.max),
                            step: 5
                        )
                    }
                }

                Toggle(
                    "launch_keypads.circular_mask",
                    isOn: Binding(
                        get: { model.dialerDraft.circleMask },
                        set: { model.dialerDraft.circleMask = $0 }
                    )
                )
                .accessibilityIdentifier("dialer.circleMaskToggle")

                ForEach(model.dialerDraft.keys) { key in
                    DialerKeyRow(
                        key: key,
                        onImport: {
                            pendingDialerKey = key.keyID
                            isImportingDialerKey = true
                        }
                    )
                }

                if model.dialerDraft.keys.isEmpty {
                    Text("media.keypads.dialer_no_keys_loaded")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Button {
                    model.stageDialerApply()
                } label: {
                    Label("media.keypads.action.stage_dialer_apply", systemImage: "tray.and.arrow.up")
                }
                .disabled(model.dialerDraft.activeKeyCount == 0)
                .accessibilityIdentifier("dialer.stageApplyButton")

                if model.dialerDraft.applyRequested && model.dialerDraft.activeKeyCount > 0 {
                    Text("media.keypads.dialer_staged")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }

                Toggle(
                    "media.keypads.stage_dialer_restore",
                    isOn: Binding(
                        get: { model.dialerDraft.restore },
                        set: { model.setDialerRestore($0) }
                    )
                )
                .accessibilityIdentifier("dialer.restoreToggle")

                if model.dialerDraft.hasPendingWork {
                    Button(role: .destructive) {
                        model.discardDialerDraft()
                    } label: {
                        Label("media.draft.discard", systemImage: "xmark.circle")
                    }
                    .accessibilityIdentifier("dialer.discardButton")
                }
            }
        } header: {
            Text("launch_keypads.section.dialer")
        }
    }

    // MARK: - Bindings

    private var appSelectionBinding: Binding<String?> {
        Binding(
            get: { model.selectedAppID },
            set: { newValue in
                model.selectedAppID = newValue
                model.discardArtworkDraft()
                Task { await model.inspectArtwork() }
            }
        )
    }

    private var dialerAppearanceBinding: Binding<DialerAppearanceStyle> {
        Binding(
            get: { model.dialerDraft.appearance },
            set: { newValue in
                model.dialerDraft.appearance = newValue
                if model.dialerDraft.source == .deviceKeys {
                    Task { await model.loadDialerKeysFromDevice() }
                }
            }
        )
    }

    private var dialerSizeBinding: Binding<DialerKeySize> {
        Binding(
            get: { model.dialerDraft.size },
            set: { model.dialerDraft.size = $0 }
        )
    }

    // MARK: - Import & Export

    private func handleArtworkImport(_ result: Result<[URL], Error>) {
        let url: URL
        switch result {
        case .success(let urls):
            guard let first = urls.first else { return }
            url = first
        case .failure(let error):
            if !isUserCancelledError(error) {
                model.errorMessage = MediaErrorText.describe(error)
            }
            return
        }
        guard !importingFile else { return }
        importingFile = true
        model.errorMessage = nil
        let generation = importGeneration
        Task {
            defer { importingFile = false }
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try MediaDocumentImport.readFile(at: url)
                }.value
                guard generation == importGeneration else { return }
                model.stageArtworkApply(imported: imported)
            } catch {
                guard generation == importGeneration else { return }
                model.errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    private func handlePasscodeDigitImport(_ result: Result<[URL], Error>) {
        guard let digit = pendingDigit else { return }
        pendingDigit = nil
        let url: URL
        switch result {
        case .success(let urls):
            guard let first = urls.first else { return }
            url = first
        case .failure(let error):
            if !isUserCancelledError(error) {
                model.errorMessage = MediaErrorText.describe(error)
            }
            return
        }
        guard !importingFile else { return }
        importingFile = true
        model.errorMessage = nil
        let generation = importGeneration
        Task {
            defer { importingFile = false }
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try MediaDocumentImport.readFile(at: url)
                }.value
                guard generation == importGeneration else { return }
                model.setPasscodeDigit(digit, data: imported.data)
            } catch {
                guard generation == importGeneration else { return }
                model.errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    private func handleDialerKeyImport(_ result: Result<[URL], Error>) {
        guard let keyID = pendingDialerKey else { return }
        pendingDialerKey = nil
        let url: URL
        switch result {
        case .success(let urls):
            guard let first = urls.first else { return }
            url = first
        case .failure(let error):
            if !isUserCancelledError(error) {
                model.errorMessage = MediaErrorText.describe(error)
            }
            return
        }
        guard !importingFile else { return }
        importingFile = true
        model.errorMessage = nil
        let generation = importGeneration
        Task {
            defer { importingFile = false }
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try MediaDocumentImport.readFile(at: url)
                }.value
                guard generation == importGeneration else { return }
                model.replaceDialerKey(keyID, with: imported)
            } catch {
                guard generation == importGeneration else { return }
                model.errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    private func handleDialerThemeImport(_ result: Result<[URL], Error>) {
        let url: URL
        switch result {
        case .success(let urls):
            guard let first = urls.first else { return }
            url = first
        case .failure(let error):
            if !isUserCancelledError(error) {
                model.errorMessage = MediaErrorText.describe(error)
            }
            return
        }
        guard !importingFile else { return }
        importingFile = true
        model.errorMessage = nil
        let generation = importGeneration
        Task {
            defer { importingFile = false }
            await model.importDialerTheme(from: url, isCurrent: { generation == importGeneration })
        }
    }

    private func exportArtwork() async {
        do {
            let data = try await model.exportCurrentArtwork()
            let url = try MediaTemporaryExport.write(data, suggestedName: "osmium-launch-artwork.png")
            artworkExportURL = url
            isExportingArtwork = true
        } catch {
            model.errorMessage = MediaErrorText.describe(error)
        }
    }
}

// MARK: - Rows

private let presentText = NSLocalizedString("common.present", comment: "")
private let absentText = NSLocalizedString("common.absent", comment: "")

private struct LaunchArtworkStateView: View {
    let state: LaunchArtworkState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("media.launch.slot_count", value: "\(state.count)")
            LabeledContent("media.launch.primary_size", value: "\(state.width) × \(state.height)")
            LabeledContent("media.launch.can_restore") {
                Text(state.canRestore ? presentText : absentText)
                    .foregroundStyle(.secondary)
            }

            if let preview = state.preview, let image = MediaImagePreview.image(from: preview) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 140)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityIdentifier("launch.currentPreview")
            }

            ForEach(state.slots, id: \.name) { slot in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(slot.name)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        if slot.isModified {
                            StatusBadge("media.launch.slot.modified", tone: .accent)
                        }
                        if slot.hasBackup {
                            StatusBadge("media.launch.slot.backup", tone: .positive)
                        }
                    }
                    Text(verbatim: "\(slot.width) × \(slot.height) · \(ByteFormatter.format(Int64(slot.byteCount)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct PasscodeDigitRow: View {
    let digit: Int
    let data: Data?
    let onImport: () -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(verbatim: "\(digit)")
                .font(.body.monospacedDigit().weight(.semibold))
                .frame(width: 24)

            if let data, let image = MediaImagePreview.image(from: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(systemName: "square.dashed")
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
            }

            Text(data == nil ? absentText : ByteFormatter.format(Int64(data?.count ?? 0)))
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 6)

            Button {
                onImport()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("passcode.importDigit.\(digit)")

            if data != nil {
                Button(role: .destructive) {
                    onClear()
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("passcode.clearDigit.\(digit)")
            }
        }
        .padding(.vertical, 2)
    }
}

private struct DialerKeyRow: View {
    let key: DialerKeyItem
    let onImport: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(key.keyID.displayLabel)
                .font(.body.monospacedDigit().weight(.semibold))
                .frame(width: 24)

            if !key.imageData.isEmpty, let image = MediaImagePreview.image(from: key.imageData) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(systemName: "square.dashed")
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
            }

            Text(key.imageData.isEmpty ? absentText : ByteFormatter.format(Int64(key.imageData.count)))
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 6)

            Button {
                onImport()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("dialer.importKey.\(key.keyID.rawValue)")
        }
        .padding(.vertical, 2)
    }
}
