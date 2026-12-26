// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Practical Audio & Capture page.
///
/// Sections: App Sounds · Call Recording Tone · Notification Capture.
/// Every control stages a page-local draft; only the top-right Apply writes.
public struct AudioCaptureModuleView: View {
    @State private var model: AudioCaptureViewModel
    @State private var preview: MediaAudioPreviewPlayer

    @State private var importingFile = false
    @State private var importGeneration = 0
    @State private var alertFailure: String?
    @State private var isImportingReplacement = false
    @State private var isImportingNewSound = false
    @State private var isImportingLog = false
    @State private var isImportingRecords = false
    @State private var pendingReplacementEntry: AppSoundEntry?
    @State private var pendingNewSoundID: UUID?
    @State private var exportURL: URL?
    @State private var isExporting = false
    @State private var manualLogText = ""
    @State private var isShowingLogEditor = false

    public init(model: AudioCaptureViewModel) {
        _model = State(initialValue: model)
        _preview = State(initialValue: MediaAudioPreviewPlayer())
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
                    applyWillLightUp: true, // offline paste/import path can always light Apply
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

            appSoundsSection
            callToneSection
            captureSection
        }
        .accessibilityIdentifier("module.detail.audioCapture")
        .disabled(importingFile)
        .onChange(of: model.errorToken) { _, _ in
            let message = model.errorMessage
            // Failure popup, not only the inline section at the top:
            // importing from a lower section must not fail silently.
            // Delayed past picker dismissal so the alert is not
            // swallowed by the dismissing cover (stage 15).
            // Log-import sheet shows its error inline; mirroring
            // here would alert underneath the open sheet (stage 18).
            guard let message, !isShowingLogEditor else { return }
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
        .navigationTitle("module.d7.audio_capture")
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
        .onDisappear {
            preview.stop()
            importGeneration += 1
        }
        .fileImporter(
            isPresented: $isImportingReplacement,
            allowedContentTypes: MediaAudioImportTypes.audio,
            allowsMultipleSelection: false
        ) { result in
            handleReplacementImport(result)
        }
        .fileImporter(
            isPresented: $isImportingNewSound,
            allowedContentTypes: MediaAudioImportTypes.audio,
            allowsMultipleSelection: false
        ) { result in
            handleNewSoundImport(result)
        }
        .fileImporter(
            isPresented: $isImportingLog,
            allowedContentTypes: MediaAudioImportTypes.text,
            allowsMultipleSelection: false
        ) { result in
            handleLogImport(result)
        }
        .fileImporter(
            isPresented: $isImportingRecords,
            allowedContentTypes: MediaAudioImportTypes.records,
            allowsMultipleSelection: false
        ) { result in
            handleRecordsImport(result)
        }
        .sheet(isPresented: $isExporting) {
            if let exportURL {
                MediaShareSheet(url: exportURL)
            }
        }
        .sheet(isPresented: $isShowingLogEditor) {
            MediaLogImportSheet(
                initialText: manualLogText,
                onImport: { text in
                    model.stageLogText(text)
                }
            )
        }
    }

    // MARK: - App Sounds

    @ViewBuilder
    private var appSoundsSection: some View {
        Section {
            if !model.canTouchPrivateTargets {
                MediaUnavailableRow(
                    reason: model.authorization.rootReason
                        ?? NSLocalizedString("media.authorization.root_missing", comment: "")
                )
            } else {
                Picker("media.audio.target_app", selection: appSelectionBinding) {
                    ForEach(model.apps) { app in
                        Text(app.name).tag(Optional(app.id))
                    }
                }
                .accessibilityIdentifier("audio.appPicker")

                Button {
                    Task {
                        await model.scanSelectedApp()
                    }
                } label: {
                    if model.isScanning {
                        ProgressView()
                    } else {
                        Label("media.audio.action.scan", systemImage: "magnifyingglass")
                    }
                }
                .disabled(model.isScanning || model.selectedApp == nil)
                .accessibilityIdentifier("audio.scanButton")

                if model.scanPartial {
                    Text("media.audio.scan_partial")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }

                if let previewError = preview.lastError {
                    Text(previewError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("audio.previewError")
                }

                if model.entries.isEmpty && !model.isScanning {
                    Text("media.audio.no_entries")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                ForEach(model.entries) { entry in
                    AppSoundEntryRow(
                        entry: entry,
                        selection: model.selections[entry.id],
                        draft: model.soundDrafts[entry.id],
                        preview: preview,
                        onInspect: {
                            Task { await model.loadSelection(for: entry) }
                        },
                        onImport: {
                            pendingReplacementEntry = entry
                            isImportingReplacement = true
                        },
                        onRestore: { model.stageRestore(for: entry) },
                        onRemoveAdded: { model.stageRemoveAdded(for: entry) },
                        onDiscard: { model.discardDraft(for: entry) },
                        onPreviewCurrent: { data in
                            preview.toggle(identifier: "current:\(entry.stableIdentifier)", data: data)
                        },
                        onPreviewImported: { data in
                            preview.toggle(identifier: "draft:\(entry.stableIdentifier)", data: data)
                        }
                    )
                }

                ForEach(model.newSoundDrafts) { draft in
                    NewNamedSoundRow(
                        draft: draft,
                        name: Binding(
                            get: { model.newSoundDrafts.first { $0.id == draft.id }?.name ?? "" },
                            set: { model.updateNewSoundDraft(id: draft.id, name: $0) }
                        ),
                        onImport: {
                            pendingNewSoundID = draft.id
                            isImportingNewSound = true
                        },
                        onRemove: { model.removeNewSoundDraft(id: draft.id) }
                    )
                }

                Button {
                    model.addNewSoundDraft()
                } label: {
                    Label("media.audio.action.add_named", systemImage: "plus.circle")
                }
                .accessibilityIdentifier("audio.addNamedButton")
            }
        } header: {
            Text("audio.section.app_sounds")
        } footer: {
            Text("audio.duration_limit")
        }
    }

    // MARK: - Call Recording Tone

    @ViewBuilder
    private var callToneSection: some View {
        Section {
            if !model.canTouchPrivateTargets {
                MediaUnavailableRow(
                    reason: model.authorization.rootReason
                        ?? NSLocalizedString("media.authorization.root_missing", comment: "")
                )
            } else {
                Button {
                    Task { await model.inspectCallTones() }
                } label: {
                    if model.isInspecting {
                        ProgressView()
                    } else {
                        Label("media.audio.action.inspect_tones", systemImage: "waveform")
                    }
                }
                .disabled(model.isInspecting)
                .accessibilityIdentifier("audio.inspectTonesButton")

                if let inspection = model.callToneInspection {
                    LabeledContent("audio.tone_state") {
                        StatusBadge(toneStateKey(for: inspection.state), tone: toneStateTone(for: inspection.state))
                    }
                    LabeledContent("audio.tone_lock") {
                        Text(inspection.isLocked ? lockedText : absentText)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("audio.tone_backup") {
                        Text(inspection.hasBackup ? presentText : absentText)
                            .foregroundStyle(.secondary)
                    }

                    ForEach(inspection.files, id: \.name) { file in
                        CallToneFileRow(status: file)
                    }
                }

                Picker("audio.tone_mode", selection: callToneModeBinding) {
                    Text("audio.tone.draft.unchanged").tag(CallToneDraftMode.unchanged)
                    Text("audio.tone.muted").tag(CallToneDraftMode.silence)
                    Text("audio.tone.restore").tag(CallToneDraftMode.restore)
                }
                .accessibilityIdentifier("audio.toneModePicker")

                Toggle(
                    "audio.lock_after_write",
                    isOn: Binding(
                        get: { model.callToneDraft.lockAfterSilence },
                        set: { model.setCallToneLockAfterSilence($0) }
                    )
                )
                .disabled(model.callToneDraft.mode != .silence)
                .accessibilityIdentifier("audio.lockAfterSilenceToggle")

                Toggle(
                    "audio.tone.unlock",
                    isOn: Binding(
                        get: { model.callToneDraft.unlock },
                        set: { model.setCallToneUnlock($0) }
                    )
                )
                .accessibilityIdentifier("audio.unlockToggle")
            }
        } header: {
            Text("audio.section.call_recording")
        }
    }

    // MARK: - Notification Capture

    @ViewBuilder
    private var captureSection: some View {
        Section {
            // Usable offline import/export first; real-time capture
            // (usually unavailable without a live provider) collapses
            // below instead of pushing the working actions down.
            Button {
                manualLogText = ""
                isShowingLogEditor = true
            } label: {
                Label("media.capture.action.paste_log", systemImage: "doc.text")
            }
            .accessibilityIdentifier("audio.pasteLogButton")

            Button {
                isImportingLog = true
            } label: {
                Label("media.capture.action.import_log", systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("audio.importLogButton")

            Button {
                isImportingRecords = true
            } label: {
                Label("media.capture.action.import_records", systemImage: "tray.and.arrow.down")
            }
            .accessibilityIdentifier("audio.importRecordsButton")

            if let draft = model.captureImportDraft {
                HStack {
                    Text(LocalizedStringKey({
                        if case .logText = draft { return "media.capture.step.import_log" }
                        return "media.capture.step.import_records"
                    }()))
                    Spacer()
                    MediaStagedBadge("media.draft.staged")
                }
            }

            Button {
                Task { await exportRecords() }
            } label: {
                Label("media.capture.action.export_records", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("audio.exportRecordsButton")

            ForEach(model.capturedSounds) { sound in
                CapturedSoundRow(
                    sound: sound,
                    onRemove: {
                        Task { await model.removeCapturedSound(id: sound.id) }
                    },
                    onForget: {
                        Task { await model.forgetCapturedSounds(bundleID: sound.bundleID) }
                    },
                    onReconfirm: {
                        Task { await model.markNeedsReconfirm(bundleID: sound.bundleID) }
                    }
                )
            }

            if model.capturedSounds.isEmpty {
                Text("media.capture.empty")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if model.captureUnavailableReason != nil && !model.isLiveCaptureRunning {
                DisclosureGroup {
                    realtimeCaptureRows
                } label: {
                    Text("audio.capture.realtime_unavailable_title")
                }
                .accessibilityIdentifier("audio.realtimeCaptureGroup")
            } else {
                realtimeCaptureRows
            }
        } header: {
            Text("audio.section.notification_capture")
        } footer: {
            Text("audio.capture_limit")
        }
    }

    @ViewBuilder
    private var realtimeCaptureRows: some View {
        LabeledContent("audio.capture_state") {
            StatusBadge(captureStateTitle, tone: model.captureState.isRunning ? .accent : .neutral)
        }

        LabeledContent("audio.capture_count", value: "\(model.capturedSounds.count)")

        Button {
            Task {
                if model.isLiveCaptureRunning {
                    await model.stopLiveCapture()
                } else {
                    await model.startLiveCapture()
                }
            }
        } label: {
            Label(
                model.isLiveCaptureRunning
                    ? LocalizedStringKey("audio.action.stop_capture")
                    : LocalizedStringKey("audio.action.start_capture"),
                systemImage: model.isLiveCaptureRunning ? "stop.circle" : "waveform.badge.magnifyingglass"
            )
        }
        .accessibilityIdentifier("audio.captureToggleButton")

        if let reason = model.captureUnavailableReason {
            MediaUnavailableRow(reason: reason)
        }
    }

    // MARK: - Bindings

    private var appSelectionBinding: Binding<String?> {
        Binding(
            get: { model.selectedAppID },
            set: { newValue in
                model.selectedAppID = newValue
                Task { await model.scanSelectedApp() }
            }
        )
    }

    private var callToneModeBinding: Binding<CallToneDraftMode> {
        Binding(
            get: { model.callToneDraft.mode },
            set: { model.setCallToneMode($0) }
        )
    }

    private var captureStateTitle: LocalizedStringKey {
        switch model.captureState {
        case .idle: return LocalizedStringKey("media.capture.state.idle")
        case .connecting: return LocalizedStringKey("media.capture.state.connecting")
        case .capturing: return LocalizedStringKey("media.capture.state.capturing")
        case .stopped: return LocalizedStringKey("media.capture.state.stopped")
        case .failed: return LocalizedStringKey("media.capture.state.failed")
        }
    }

    private func toneStateKey(for state: CallToneState) -> LocalizedStringKey {
        switch state {
        case .original: return LocalizedStringKey("audio.tone.state.original")
        case .silenced: return LocalizedStringKey("audio.tone.state.silenced")
        case .partial: return LocalizedStringKey("audio.tone.state.partial")
        }
    }

    private func toneStateTone(for state: CallToneState) -> StatusTone {
        state == .silenced ? .warning : .neutral
    }

    // MARK: - Import & Export

    private func handleReplacementImport(_ result: Result<[URL], Error>) {
        guard let entry = pendingReplacementEntry else { return }
        pendingReplacementEntry = nil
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
                model.stageReplacement(for: entry, imported: imported)
            } catch {
                guard generation == importGeneration else { return }
                model.errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    private func handleNewSoundImport(_ result: Result<[URL], Error>) {
        guard let id = pendingNewSoundID else { return }
        pendingNewSoundID = nil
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
                model.updateNewSoundDraft(id: id, imported: imported)
            } catch {
                guard generation == importGeneration else { return }
                model.errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    private func handleLogImport(_ result: Result<[URL], Error>) {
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
                // A log is text: cap before materializing a String
                // from up to 64 MB of bytes (stage 15).
                guard imported.data.count <= 8 * 1024 * 1024,
                      let text = String(data: imported.data, encoding: .utf8) else {
                    model.errorMessage = NSLocalizedString("media.capture.log_not_text", comment: "")
                    return
                }
                model.stageLogText(text)
            } catch {
                guard generation == importGeneration else { return }
                model.errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    private func handleRecordsImport(_ result: Result<[URL], Error>) {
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
                model.stageRecords(data: imported.data)
            } catch {
                guard generation == importGeneration else { return }
                model.errorMessage = MediaErrorText.describe(error)
            }
        }
    }

    private func exportRecords() async {
        do {
            let data = try await model.exportRecords()
            let url = try MediaTemporaryExport.write(data, suggestedName: "osmium-captured-sounds.plist")
            exportURL = url
            isExporting = true
        } catch {
            model.errorMessage = MediaErrorText.describe(error)
        }
    }
}

// MARK: - Rows

private struct AppSoundEntryRow: View {
    let entry: AppSoundEntry
    let selection: AppSoundSelection?
    let draft: AppSoundDraft?
    let preview: MediaAudioPreviewPlayer
    let onInspect: () -> Void
    let onImport: () -> Void
    let onRestore: () -> Void
    let onRemoveAdded: () -> Void
    let onDiscard: () -> Void
    let onPreviewCurrent: (Data) -> Void
    let onPreviewImported: (Data) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.path)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                    Text(ByteFormatter.format(entry.bytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if let draft, draft.hasPendingWork {
                    MediaStagedBadge("media.draft.staged")
                }
            }

            if let group = entry.group {
                Text(group)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let selection {
                HStack(spacing: 10) {
                    StatusBadge(
                        selection.canRestore
                            ? LocalizedStringKey("media.audio.badge.restorable")
                            : LocalizedStringKey("media.audio.badge.original"),
                        tone: selection.canRestore ? .accent : .neutral
                    )
                    if selection.isAddedOverride {
                        StatusBadge("media.audio.badge.added", tone: .warning)
                    }
                    Text(String(format: "%.2fs", selection.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Button {
                    onPreviewCurrent(selection.current.data)
                } label: {
                    Label(
                        preview.isPlaying("current:\(entry.stableIdentifier)")
                            ? LocalizedStringKey("media.preview.stop")
                            : LocalizedStringKey("media.preview.play_current"),
                        systemImage: preview.isPlaying("current:\(entry.stableIdentifier)") ? "stop.fill" : "play.fill"
                    )
                }
                .accessibilityIdentifier("audio.previewCurrent.\(entry.stableIdentifier)")
            } else {
                Button {
                    onInspect()
                } label: {
                    Label("media.audio.action.inspect_entry", systemImage: "info.circle")
                }
                .accessibilityIdentifier("audio.inspectEntry.\(entry.stableIdentifier)")
            }

            HStack(spacing: 12) {
                Button {
                    onImport()
                } label: {
                    Label("media.audio.action.import_replacement", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("audio.importReplacement.\(entry.stableIdentifier)")
            }

            if selection?.canRestore == true {
                Button {
                    onRestore()
                } label: {
                    Label("media.audio.action.restore", systemImage: "arrow.uturn.backward")
                }
                .accessibilityIdentifier("audio.restore.\(entry.stableIdentifier)")
            }

            if selection?.isAddedOverride == true {
                Button(role: .destructive) {
                    onRemoveAdded()
                } label: {
                    Label("media.audio.action.remove_added", systemImage: "trash")
                }
                .accessibilityIdentifier("audio.removeAdded.\(entry.stableIdentifier)")
            }

            if let draft, draft.hasPendingWork {
                VStack(alignment: .leading, spacing: 4) {
                    switch draft.action {
                    case .replace:
                        if let imported = draft.imported {
                            Text(
                                String(
                                    format: NSLocalizedString("media.audio.staged_replacement", comment: ""),
                                    imported.fileName,
                                    ByteFormatter.format(Int64(imported.byteCount))
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)

                            Button {
                                onPreviewImported(imported.data)
                            } label: {
                                Label(
                                    preview.isPlaying("draft:\(entry.stableIdentifier)")
                                        ? LocalizedStringKey("media.preview.stop")
                                        : LocalizedStringKey("media.preview.play_draft"),
                                    systemImage: preview.isPlaying("draft:\(entry.stableIdentifier)") ? "stop.fill" : "play.fill"
                                )
                            }
                        }
                    case .restore:
                        Text("media.audio.staged_restore")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    case .removeAdded:
                        Text("media.audio.staged_remove")
                            .font(.caption)
                            .foregroundStyle(.red)
                    case .none:
                        EmptyView()
                    }

                    Button(role: .destructive) {
                        onDiscard()
                    } label: {
                        Label("media.draft.discard", systemImage: "xmark.circle")
                    }
                    .accessibilityIdentifier("audio.discard.\(entry.stableIdentifier)")
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct NewNamedSoundRow: View {
    let draft: NewNamedSoundDraft
    @Binding var name: String
    let onImport: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("media.audio.new_sound_name", text: $name)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("audio.newSoundName.\(draft.id)")

            if let imported = draft.imported {
                Text(
                    String(
                        format: NSLocalizedString("media.audio.staged_import", comment: ""),
                        imported.fileName,
                        ByteFormatter.format(Int64(imported.byteCount))
                    )
                )
                .font(.caption)
                .foregroundStyle(Color.accentColor)
            }

            HStack(spacing: 12) {
                Button {
                    onImport()
                } label: {
                    Label("media.audio.action.import_file", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("audio.newSoundImport.\(draft.id)")

                Button(role: .destructive) {
                    onRemove()
                } label: {
                    Label("media.draft.discard", systemImage: "xmark.circle")
                }
                .accessibilityIdentifier("audio.newSoundRemove.\(draft.id)")
            }
        }
        .padding(.vertical, 2)
    }
}

private let presentText = NSLocalizedString("common.present", comment: "")
private let absentText = NSLocalizedString("common.absent", comment: "")
private let lockedText = NSLocalizedString("common.always_on", comment: "")

private struct CallToneFileRow: View {
    let status: CallToneFileStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(status.name)
                    .font(.caption.monospaced())
                Spacer(minLength: 6)
                StatusBadge(
                    status.present
                        ? LocalizedStringKey("common.present")
                        : LocalizedStringKey("common.absent"),
                    tone: status.present ? .neutral : .warning
                )
            }
            HStack(spacing: 8) {
                if status.silent {
                    StatusBadge("audio.tone.file.silent", tone: .warning)
                }
                if status.locked {
                    StatusBadge("audio.tone.file.locked", tone: .critical)
                }
                if status.hasBackup {
                    StatusBadge("audio.tone.file.backup", tone: .positive)
                }
                if let peak = status.peakAmplitude {
                    Text(String(format: "%.4f", peak))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct CapturedSoundRow: View {
    let sound: CapturedNotificationSound
    let onRemove: () -> Void
    let onForget: () -> Void
    let onReconfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(sound.cleanFilename)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 6)
                Text(sound.origin.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(sound.bundleID)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            if let location = sound.relativeLocation {
                Text(location)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if sound.needsReconfirm == true {
                StatusBadge("media.capture.needs_reconfirm", tone: .warning)
            }

            HStack(spacing: 12) {
                Button {
                    onReconfirm()
                } label: {
                    Label("media.capture.action.reconfirm", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("capture.reconfirm.\(sound.stableIdentifier)")

                Button(role: .destructive) {
                    onRemove()
                } label: {
                    Label("media.capture.action.remove", systemImage: "trash")
                }
                .accessibilityIdentifier("capture.remove.\(sound.stableIdentifier)")

                Button(role: .destructive) {
                    onForget()
                } label: {
                    Label("media.capture.action.forget_bundle", systemImage: "trash.slash")
                }
                .accessibilityIdentifier("capture.forget.\(sound.bundleID)")
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Shared Sheets & Types

public enum MediaAudioImportTypes {
    public static let audio: [UTType] = [
        .audio,
        UTType(filenameExtension: "caf") ?? .audio,
        UTType(filenameExtension: "m4a") ?? .audio,
        UTType(filenameExtension: "aiff") ?? .audio
    ]

    public static let text: [UTType] = [.plainText, .text, .data]

    public static let records: [UTType] = [
        .propertyList,
        .json,
        .data
    ]
}

public struct MediaShareSheet: UIViewControllerRepresentable {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

public struct MediaLogImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var isImporting = false
    @State private var errorMessage: String?

    private let onImport: @MainActor (String) async -> Bool

    public init(
        initialText: String = "",
        onImport: @escaping @MainActor (String) async -> Bool
    ) {
        _text = State(initialValue: initialText)
        self.onImport = onImport
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("media.capture.paste_log") {
                    TextEditor(text: $text)
                        .font(.body.monospaced())
                        .frame(minHeight: 220)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("capture.logTextView")
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("media.capture.action.paste_log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("media.capture.action.stage_import") {
                        Task { await submit() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isImporting || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("capture.logImportConfirm")
                }
            }
        }
    }

    private func submit() async {
        isImporting = true
        defer { isImporting = false }

        if await onImport(text) {
            dismiss()
        } else {
            errorMessage = NSLocalizedString("media.capture.import_failed", comment: "")
        }
    }
}
