import SwiftUI

public struct ConfigTransferView: View {
    @State private var model: ConfigTransferViewModel

    @State private var isImporting = false

    public init(
        engine: any ConfigMigrationProtocol,
        journalReader: (any ConfigMigrationJournalReading)? = nil
    ) {
        _model = State(
            initialValue: ConfigTransferViewModel(engine: engine, journalReader: journalReader)
        )
    }

    public var body: some View {
        List {
            if let loadError = model.loadError {
                Section("common.error") {
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("config.loadError")
                }
            }

            storeSection
            importSection
            draftSection
            if showsPreviewSection { previewSection }
            if let receipt = model.receipt { receiptSection(receipt) }
            if let receipt = model.resumeReceipt { resumeReceiptSection(receipt) }
            exportActionsSection
            if let share = model.exportShare { exportResultSection(share) }
            outcomeSection
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("module.detail.configTransfer")
        .navigationTitle("module.e6.config_transfer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.hasModifiedDraft {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.apply") {
                        Task { await model.apply() }
                    }
                    .disabled(!model.canApply)
                    .accessibilityIdentifier("config.apply")
                }
            }
        }
        .task { await model.refresh() }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.osmiumTransferDocument],
            allowsMultipleSelection: false
        ) { result in
            // Only Sendable values are captured across the async hop.
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { @MainActor in
                    await model.prepareImport(from: url)
                }
            case .failure(let error):
                let message = SettingsTransferErrorText.describe(error)
                Task { @MainActor in
                    model.reportImportPickerFailure(message: message)
                }
            }
        }
    }

    // MARK: - Store inspection

    private var storeSection: some View {
        Section {
            if model.isLoading && model.inspection == nil {
                ProgressView("config.loading")
            }

            if let inspection = model.inspection {
                LabeledContent("config.store.schema", value: "\(inspection.schemaVersion)")
                LabeledContent("config.store.digest") {
                    Text(inspection.rawSHA256 ?? NSLocalizedString("common.absent", comment: ""))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if case .readOnlyFutureVersion(let found, let maxSupported) = inspection.accessMode {
                    StatusBadge("config.store.read_only", systemImage: "lock.fill", tone: .warning)
                    Text(
                        String(
                            format: NSLocalizedString("config.store.read_only.detail", comment: ""),
                            found,
                            maxSupported
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    StatusBadge("config.store.read_write", systemImage: "checkmark.circle.fill", tone: .positive)
                }
            }

            if let snapshot = model.snapshot {
                LabeledContent("config.store.tools", value: "\(snapshot.toolConfigs.count)")
                if !snapshot.toolConfigs.isEmpty {
                    // Imported tool configs are stored for export/migration
                    // only; nothing applies them to Osmium's own settings.
                    Text("config.store.tools.stored_only")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("config.store.tools.storedOnly")
                }
                LabeledContent("config.store.presets", value: "\(snapshot.statusPresets.count)")
                LabeledContent("config.store.migrations", value: "\(snapshot.appliedMigrationIDs.count)")
                LabeledContent("config.store.updated") {
                    Text(snapshot.updatedAt, format: .dateTime)
                        .foregroundStyle(.secondary)
                }
            }

            if let journal = model.journal {
                LabeledContent("config.journal.id") {
                    Text(journal.migrationID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                LabeledContent("config.journal.state") {
                    StatusBadge(Self.journalStateKey(journal.state), tone: Self.journalTone(journal.state))
                }
                LabeledContent("config.journal.source", value: Self.sourceTitle(journal.sourceTool))
                if let reason = journal.failureReason {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("config.journal.none")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await model.refresh() }
            } label: {
                Label("common.refresh", systemImage: "arrow.clockwise")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("config.refresh")
        } header: {
            Text("config.section.store")
        } footer: {
            Text("config.footer.store")
        }
    }

    // MARK: - Import

    private var importSection: some View {
        Section {
            Button {
                isImporting = true
            } label: {
                Label("config.action.import", systemImage: "square.and.arrow.down")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("config.import")

            if model.isReadingDocument {
                ProgressView("config.reading")
            }
            if let draftError = model.draftError {
                Text(draftError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("config.draftError")
            }
            if let pending = model.pendingImport {
                LabeledContent("config.import.file", value: pending.fileName)
                LabeledContent("config.import.bytes", value: "\(pending.data.count)")
            }

            Button {
                Task { await model.refreshPreview() }
            } label: {
                Label("config.action.refresh_preview", systemImage: "eye")
            }
            .disabled(model.isOperating || model.pendingImport == nil)
            .accessibilityIdentifier("config.refreshPreview")
        } header: {
            Text("config.section.import")
        } footer: {
            Text("config.footer.import")
        }
    }

    // MARK: - Draft options and queued writes

    private var draftSection: some View {
        Section {
            Picker(
                "config.source_hint",
                selection: Binding(
                    get: { model.sourceHint },
                    set: { newValue in
                        model.setSourceHint(newValue)
                        Task { await model.refreshPreview() }
                    }
                )
            ) {
                Text("config.source.auto").tag(UpstreamToolSource?.none)
                ForEach(UpstreamToolSource.allCases, id: \.self) { source in
                    Text(Self.sourceTitle(source)).tag(UpstreamToolSource?.some(source))
                }
            }
            .accessibilityIdentifier("config.sourceHint")

            Toggle(
                "config.option.status_bar_archive",
                isOn: Binding(
                    get: { model.supportsStatusBarArchive },
                    set: { newValue in
                        model.setSupportsStatusBarArchive(newValue)
                        Task { await model.refreshPreview() }
                    }
                )
            )
            .accessibilityIdentifier("config.option.statusBarArchive")

            Toggle(
                "config.option.replace_presets",
                isOn: Binding(
                    get: { model.replaceStatusPresets },
                    set: { newValue in
                        model.setReplaceStatusPresets(newValue)
                        Task { await model.refreshPreview() }
                    }
                )
            )
            .accessibilityIdentifier("config.option.replacePresets")

            Toggle(
                "config.option.restrict_facet",
                isOn: Binding(
                    get: { model.restrictFacetPreferences },
                    set: { newValue in
                        model.setRestrictFacetPreferences(newValue)
                        Task { await model.refreshPreview() }
                    }
                )
            )
            .accessibilityIdentifier("config.option.restrictFacet")

            if model.restrictFacetPreferences {
                ForEach(UpstreamToolSchemaCatalog.facetKnownPreferences.sorted(), id: \.self) { key in
                    Toggle(
                        key,
                        isOn: Binding(
                            get: { model.allowedFacetPreferenceKeys.contains(key) },
                            set: { newValue in
                                model.setFacetPreferenceKey(key, allowed: newValue)
                                Task { await model.refreshPreview() }
                            }
                        )
                    )
                    .font(.caption.monospaced())
                }
            }

            TextField(
                "config.migration_id",
                text: Binding(
                    get: { model.migrationIDDraft },
                    set: { model.setMigrationIDDraft($0) }
                )
            )
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityIdentifier("config.migrationID")

            Button {
                model.stageResumeInterrupted()
            } label: {
                Label("config.action.resume", systemImage: "arrow.clockwise.circle")
            }
            .disabled(model.isApplying || !model.hasInterruptedMigration || model.isResumeQueued)
            .accessibilityIdentifier("config.resume")
            if !model.hasInterruptedMigration {
                Text("config.resume.none")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("config.resume.none")
            }

            if model.queuedIntents.isEmpty {
                Text("config.draft.empty")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("config.draft.empty")
            } else {
                ForEach(model.queuedIntents) { intent in
                    intentRow(intent)
                }
                Button("config.action.discard", role: .destructive) {
                    model.discardDraft()
                }
                .accessibilityIdentifier("config.discard")
            }
        } header: {
            Text("config.section.options")
        } footer: {
            Text("config.footer.options")
        }
    }

    private func intentRow(_ intent: ConfigTransferViewModel.WriteIntent) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "tray.full")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(Self.intentTitle(intent))
                    .font(.subheadline)
                if case .migrate(let pending) = intent {
                    Text(pending.fileName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            Button(role: .destructive) {
                model.removeIntent(intent)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("config.intent.remove.\(intent.slot)")
        }
        .accessibilityIdentifier("config.intent.\(intent.slot)")
    }

    private static func intentTitle(_ intent: ConfigTransferViewModel.WriteIntent) -> LocalizedStringKey {
        switch intent {
        case .migrate: return "config.intent.migrate"
        case .resumeInterrupted: return "config.intent.resume"
        }
    }

    // MARK: - Preview

    private var showsPreviewSection: Bool {
        model.pendingImport != nil || model.preview != nil || model.previewError != nil
    }

    private var previewSection: some View {
        Section {
            if model.isPreviewing {
                ProgressView("config.previewing")
            }
            if let previewError = model.previewError {
                Text(previewError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("config.previewError")
            }

            if let preview = model.preview {
                LabeledContent("config.preview.source", value: Self.sourceTitle(preview.sourceTool))
                LabeledContent("config.preview.schema", value: "\(preview.schemaVersion)")
                LabeledContent("config.preview.digest") {
                    Text(preview.payloadSHA256)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                LabeledContent("config.preview.presets", value: "\(preview.presetCount)")
                keyList("config.preview.compatible", preview.compatibleKeys, id: "config.preview.compatible")
                keyList("config.preview.conflicting", preview.conflictingKeys, id: "config.preview.conflicting")
                keyList("config.preview.ignored", preview.ignoredKeys, id: "config.preview.ignored")
                keyList("config.preview.explicit_false", preview.explicitFalseKeys, id: "config.preview.explicit_false")
                keyList("config.preview.missing", preview.missingKnownKeys, id: "config.preview.missing")
                keyList("config.preview.excluded", preview.excludedSensitiveKeys, id: "config.preview.excluded")
                keyList("config.preview.unknown", preview.unknownFields.keys.sorted(), id: "config.preview.unknown")

                if preview.canApply {
                    StatusBadge("config.preview.can_apply", systemImage: "info.circle", tone: .accent)
                } else {
                    StatusBadge("config.preview.read_only", systemImage: "lock.fill", tone: .warning)
                }
            } else if model.previewError == nil {
                Text("config.preview.pending")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("config.section.preview")
        } footer: {
            Text("config.footer.preview")
        }
    }

    private func keyList(_ title: LocalizedStringKey, _ keys: [String], id: String) -> some View {
        DisclosureGroup {
            if keys.isEmpty {
                Text("config.preview.none")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(keys, id: \.self) { key in
                    Text(key)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        } label: {
            LabeledContent(title, value: "\(keys.count)")
        }
        .accessibilityIdentifier(id)
    }

    // MARK: - Receipts

    private func receiptSection(_ receipt: ConfigMigrationReceipt) -> some View {
        Section {
            LabeledContent("config.receipt.id") {
                Text(receipt.migrationID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("config.receipt.status") {
                StatusBadge(
                    Self.statusKey(receipt.status),
                    systemImage: "checkmark.seal.fill",
                    tone: receipt.status == .alreadyApplied ? .neutral : .positive
                )
            }
            LabeledContent("config.receipt.source", value: Self.sourceTitle(receipt.sourceTool))
            LabeledContent("config.receipt.store_digest") {
                Text(receipt.resultingStoreSHA256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("config.receipt.snapshot_digest") {
                Text(receipt.snapshotSHA256 ?? NSLocalizedString("common.absent", comment: ""))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("config.receipt.unknown", value: "\(receipt.preservedUnknownFieldCount)")
            if !receipt.excludedSensitiveKeys.isEmpty {
                keyList(
                    "config.receipt.excluded",
                    receipt.excludedSensitiveKeys,
                    id: "config.receipt.excluded"
                )
            }
        } header: {
            Text("config.section.receipt")
        } footer: {
            Text(receipt.status == .alreadyApplied
                ? NSLocalizedString("config.footer.receipt_already", comment: "")
                : NSLocalizedString("config.footer.receipt", comment: ""))
        }
    }

    private func resumeReceiptSection(_ receipt: ConfigMigrationReceipt) -> some View {
        Section {
            LabeledContent("config.receipt.id") {
                Text(receipt.migrationID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("config.receipt.status") {
                StatusBadge(Self.statusKey(receipt.status), systemImage: "arrow.clockwise.circle.fill", tone: .positive)
            }
            LabeledContent("config.receipt.store_digest") {
                Text(receipt.resultingStoreSHA256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } header: {
            Text("config.section.resume_receipt")
        } footer: {
            Text("config.footer.resume_receipt")
        }
    }

    // MARK: - Export

    private var exportActionsSection: some View {
        Section {
            if model.isExporting {
                ProgressView("config.exporting")
            }
            if let exportError = model.exportError {
                Text(exportError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("config.exportError")
            }

            Button {
                Task { await model.exportConfiguration(format: .osmiumBundleV1) }
            } label: {
                Label("config.action.export_osmium", systemImage: "square.and.arrow.up")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("config.exportOsmium")

            Button {
                Task { await model.exportConfiguration(format: .facetPortableV1) }
            } label: {
                Label("config.action.export_facet", systemImage: "square.and.arrow.up")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("config.exportFacet")
        } header: {
            Text("config.section.export")
        } footer: {
            Text("config.footer.export")
        }
    }

    private func exportResultSection(_ share: ConfigTransferViewModel.ExportShare) -> some View {
        Section("config.section.export_result") {
            LabeledContent("config.export.file", value: share.fileName)
            LabeledContent("config.export.bytes", value: "\(share.byteCount)")
            LabeledContent("config.export.entries", value: "\(share.entryCount)")
            LabeledContent("config.export.digest") {
                Text(share.sha256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            ShareLink(item: share.url) {
                Label("config.action.share", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("config.share")
        }
    }

    // MARK: - Outcome

    private var outcomeSection: some View {
        Section {
            if let applyError = model.applyError {
                Text(applyError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("config.applyError")
            }
            ForEach(model.outcomes) { outcome in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: outcome.isFailure ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(outcome.isFailure
                            ? StatusTone.critical.foregroundColor
                            : StatusTone.positive.foregroundColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.intentTitle(outcome.intent))
                        if let reason = outcome.reason {
                            Text(reason)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .accessibilityIdentifier("config.outcome.\(outcome.intent.slot)")
            }
            if model.didApplySuccessfully {
                StatusBadge("config.message.applied", systemImage: "checkmark.seal.fill", tone: .positive)
                    .accessibilityIdentifier("config.applied")
            }
        } header: {
            Text("config.section.outcome")
        } footer: {
            Text("config.footer.outcome")
        }
    }

    // MARK: - Formatting helpers

    static func sourceTitle(_ source: UpstreamToolSource) -> String {
        switch source {
        case .osmium: return NSLocalizedString("config.source.osmium", comment: "")
        case .facet: return NSLocalizedString("config.source.facet", comment: "")
        case .wqFiles: return NSLocalizedString("config.source.wq_files", comment: "")
        case .gestaltX: return NSLocalizedString("config.source.gestaltx", comment: "")
        case .regitela: return NSLocalizedString("config.source.regitela", comment: "")
        case .filzaWorse: return NSLocalizedString("config.source.filza_worse", comment: "")
        }
    }

    static func statusKey(_ status: ConfigMigrationStatus) -> LocalizedStringKey {
        switch status {
        case .applied: return "config.status.applied"
        case .alreadyApplied: return "config.status.already_applied"
        case .resumedAndApplied: return "config.status.resumed"
        }
    }

    static func journalStateKey(_ state: ConfigMigrationJournalState) -> LocalizedStringKey {
        switch state {
        case .inProgress: return "config.journal.state.in_progress"
        case .completed: return "config.journal.state.completed"
        case .rolledBack: return "config.journal.state.rolled_back"
        case .failed: return "config.journal.state.failed"
        }
    }

    static func journalTone(_ state: ConfigMigrationJournalState) -> StatusTone {
        switch state {
        case .inProgress: return .warning
        case .completed: return .positive
        case .rolledBack: return .neutral
        case .failed: return .critical
        }
    }
}
