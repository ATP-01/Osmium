import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Rows

/// Honest authorization banner. Never claims device access that was not granted.
struct AppAuthorizationRequiredRow: View {
    let messageKey: LocalizedStringKey
    let identifier: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(StatusTone.warning.foregroundColor)
                .padding(.top, 2)
                .accessibilityHidden(true)

            Text(messageKey)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

struct AppOutcomeRow: View {
    let outcome: DataBackupViewModel.Outcome

    var body: some View {
        switch outcome {
        case .info(let message):
            Label(message, systemImage: "info.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("apps.outcome.info")
        case .verified(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(StatusTone.positive.foregroundColor)
                .accessibilityIdentifier("apps.outcome.verified")
        case .partial(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(StatusTone.warning.foregroundColor)
                .accessibilityIdentifier("apps.outcome.partial")
        case .failure(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(StatusTone.critical.foregroundColor)
                .accessibilityIdentifier("apps.outcome.failure")
        case .cancelled:
            Label("common.cancelled", systemImage: "slash.circle")
                .font(.subheadline)
                .foregroundStyle(StatusTone.warning.foregroundColor)
                .accessibilityIdentifier("apps.outcome.cancelled")
        }
    }
}

struct CleanerOutcomeRow: View {
    let outcome: CleanerViewModel.Outcome

    var body: some View {
        switch outcome {
        case .info(let message):
            Label(message, systemImage: "info.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("cleaner.outcome.info")
        case .verified(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(StatusTone.positive.foregroundColor)
                .accessibilityIdentifier("cleaner.outcome.verified")
        case .partial(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(StatusTone.warning.foregroundColor)
                .accessibilityIdentifier("cleaner.outcome.partial")
        case .failure(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(StatusTone.critical.foregroundColor)
                .accessibilityIdentifier("cleaner.outcome.failure")
        case .cancelled:
            Label("cleaner.result.cancelled", systemImage: "slash.circle")
                .font(.subheadline)
                .foregroundStyle(StatusTone.warning.foregroundColor)
                .accessibilityIdentifier("cleaner.outcome.cancelled")
        }
    }
}

// MARK: - Data & Backups

public struct DataBackupModuleView: View {
    private let container: AppContainer
    @State private var model: DataBackupViewModel
    @State private var isImporting = false
    @State private var alertFailure: String?

    public init(container: AppContainer) {
        self.container = container
        _model = State(initialValue: DataBackupViewModel(service: container.appToolboxService))
    }

    public var body: some View {
        List {
            if model.requiresAuthorization {
                Section {
                    AppAuthorizationRequiredRow(messageKey: "backup.authorization_required", identifier: "backup.authorizationRequired")
                }
            } else if model.authorizationUnverified {
                Section {
                    AppAuthorizationRequiredRow(messageKey: "backup.authorization_unverified", identifier: "backup.authorizationUnverified")
                }
            }

            if let errorMessage = model.errorMessage {
                Section("common.error") {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("backup.error")
                }
            }

            if let autoLoadError = model.autoLoadError {
                Section {
                    Label(autoLoadError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(StatusTone.warning.foregroundColor)
                        .accessibilityIdentifier("backup.autoLoadError")
                }
            }

            if let outcome = model.outcome {
                Section("common.results") {
                    AppOutcomeRow(outcome: outcome)
                }
            }

            Section {
                Picker("backup.operation", selection: Binding(
                    get: { model.draft.operation },
                    set: { model.setOperation($0) }
                )) {
                    Text("backup.operation.create").tag(DataBackupViewModel.WriteOperation.createBackup)
                    Text("backup.operation.restore").tag(DataBackupViewModel.WriteOperation.restore)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("backup.operationPicker")
            }

            if model.draft.operation == .restore {
            Section("backup.section.source") {
                Button {
                    model.beginSourceSelection()
                    isImporting = true
                } label: {
                    Label("backup.action.choose_source", systemImage: "folder.badge.plus")
                }
                .disabled(model.isWorking || model.isApplying)
                .accessibilityIdentifier("backup.chooseSource")

                if let source = model.draft.sourceURL {
                    LabeledContent("backup.source.selected") {
                        Text(source.lastPathComponent)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                } else {
                    Text("backup.source.none")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if !model.inspected.isEmpty {
                    Picker("backup.source.descriptors", selection: Binding(
                        get: { model.draft.descriptorIndex },
                        set: { model.selectDescriptor(at: $0) }
                    )) {
                        ForEach(model.inspected.indices, id: \.self) { index in
                            Text(model.inspected[index].displayName).tag(index)
                        }
                    }
                    .accessibilityIdentifier("backup.descriptorPicker")

                    if let descriptor = model.selectedDescriptor {
                        LabeledContent("backup.source.format", value: formatLabel(descriptor.format))
                        LabeledContent("backup.source.bundle", value: descriptor.bundleID)
                        LabeledContent("backup.source.parts", value: descriptor.parts.joined(separator: ", "))
                        LabeledContent("backup.source.default_merge", value: descriptor.defaultMergeSemantics.rawValue)
                        if !descriptor.groups.isEmpty {
                            LabeledContent("backup.source.groups", value: descriptor.groups.joined(separator: ", "))
                        }
                        if descriptor.hasKeychain {
                            Label("backup.source.keychain", systemImage: "key.fill")
                                .font(.footnote)
                                .foregroundStyle(StatusTone.warning.foregroundColor)
                        }
                        if !descriptor.ignoredEntries.isEmpty {
                            LabeledContent("backup.source.ignored", value: descriptor.ignoredEntries.joined(separator: ", "))
                        }
                        if let createdAt = descriptor.createdAt {
                            LabeledContent("backup.source.created") {
                                Text(createdAt, format: .dateTime)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        Task { await model.stageCurrentImport() }
                    } label: {
                        Label("backup.action.stage", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(model.isWorking || model.isApplying || model.selectedDescriptor == nil || model.draft.sourceURL == nil)
                    .accessibilityIdentifier("backup.stage")
                }

                if let staged = model.staged {
                    LabeledContent("backup.staged.parts", value: staged.staged.restoredParts.joined(separator: ", "))
                    LabeledContent("backup.staged.symlinks", value: "\(staged.staged.skippedSymlinks)")
                    ForEach(staged.staged.warnings, id: \.self) { warning in
                        Text(warning)
                            .font(.footnote)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                    }
                    Text("backup.staged.footer")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Menu {
                        Button("backup.action.export.zip") {
                            Task { await model.exportStagedArchive(format: .zip) }
                        }
                        Button("backup.action.export.tar") {
                            Task { await model.exportStagedArchive(format: .tar) }
                        }
                        Button("backup.action.export.targz") {
                            Task { await model.exportStagedArchive(format: .tarGzip) }
                        }
                    } label: {
                        Label("backup.action.export", systemImage: "square.and.arrow.up")
                    }
                    .disabled(model.isWorking || model.isApplying)
                    .accessibilityIdentifier("backup.export")

                    Button(role: .destructive) {
                        model.discardStagedImport()
                    } label: {
                        Label("backup.action.discard_staged", systemImage: "trash")
                    }
                    .accessibilityIdentifier("backup.discardStaged")
                }

                if let export = model.lastExportReceipt {
                    LabeledContent("backup.action.export") {
                        Text(export.archiveURL.lastPathComponent)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    ShareLink(item: export.archiveURL) {
                        Label("backup.action.share_archive", systemImage: "square.and.arrow.up")
                    }
                    // Opening the share sheet while an op runs lets
                    // its failure alert present underneath the sheet
                    // and stick the queue; gate like every other
                    // cover-opener on this page.
                    .disabled(model.isWorking || model.isApplying)
                    .accessibilityIdentifier("backup.shareArchive")
                }
            }

            }

            Section("backup.section.target") {
                Button {
                    Task { await model.loadInstances() }
                } label: {
                    Label("backup.target.load", systemImage: "arrow.clockwise")
                }
                .disabled(model.isWorking || model.isApplying || model.requiresAuthorization)
                .accessibilityIdentifier("backup.loadInstances")

                if model.instances.isEmpty {
                    Text("backup.target.none")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("backup.target.selected", selection: Binding(
                        get: { model.draft.targetInstanceID },
                        set: { newValue in
                            guard let newValue,
                                  let instance = model.instances.first(where: { $0.id == newValue }) else { return }
                            model.selectTarget(instance)
                        }
                    )) {
                        Text("common.select").tag(String?.none)
                        ForEach(model.instances, id: \.id) { instance in
                            Text("\(instance.displayName) · \(instance.instanceID)")
                                .tag(String?.some(instance.id))
                        }
                    }
                    .accessibilityIdentifier("backup.targetPicker")
                }

                if let target = model.targetInstance {
                    LabeledContent("backup.source.bundle", value: target.bundleID)
                    LabeledContent("apps.origin.instance", value: target.instanceID)
                    LabeledContent("apps.origin.host", value: target.hostID)
                }
            }

            Section("backup.section.policy") {
                TextField("backup.default_note", text: $model.draft.note)
                    .accessibilityIdentifier("backup.note")

                if model.draft.operation == .restore {
                    Picker("backup.restore_mode", selection: $model.draft.mergeSemantics) {
                        Text("backup.merge.preserve_extra").tag(BackupMergeSemantics.preserveExtra)
                        Text("backup.merge.replace_parts").tag(BackupMergeSemantics.replaceParts)
                        Text("backup.merge.exact_restore").tag(BackupMergeSemantics.exactRestore)
                    }
                    .accessibilityIdentifier("backup.mergeSemantics")

                    Toggle("backup.keep_safety", isOn: $model.draft.keepSafetyBackupAfterSuccess)
                        .accessibilityIdentifier("backup.keepSafety")

                    Button {
                        Task { await model.planRestore() }
                    } label: {
                        Label("backup.action.plan", systemImage: "list.bullet.rectangle")
                    }
                    .disabled(!model.canPlan)
                    .accessibilityIdentifier("backup.plan")
                }
            }

            if let plan = model.plan {
                Section("backup.plan.title") {
                    LabeledContent("backup.plan.semantics", value: plan.mergeSemantics.rawValue)
                    LabeledContent("backup.plan.restore_parts", value: plan.partsToRestore.joined(separator: ", "))
                    LabeledContent(
                        "backup.plan.purge_parts",
                        value: plan.partsToPurge.isEmpty
                            ? NSLocalizedString("backup.plan.no_purge", comment: "")
                            : plan.partsToPurge.joined(separator: ", ")
                    )
                    if !plan.groupsToRestore.isEmpty {
                        LabeledContent("backup.plan.groups", value: plan.groupsToRestore.joined(separator: ", "))
                    }
                    LabeledContent("backup.plan.protected", value: plan.protectedEntries.sorted().joined(separator: ", "))
                    LabeledContent("backup.plan.safety") {
                        Text(
                            plan.keepSafetyBackupAfterSuccess
                                ? "backup.plan.safety_keep"
                                : "backup.plan.safety_drop"
                        )
                        .foregroundStyle(.secondary)
                    }
                    if let diff = plan.expectedDiff {
                        LabeledContent("backup.plan.diff_added", value: "\(diff.added.count)")
                        LabeledContent("backup.plan.diff_modified", value: "\(diff.modified.count)")
                        LabeledContent("backup.plan.diff_removed", value: "\(diff.removed.count)")
                        if !diff.unreadable.isEmpty {
                            LabeledContent("backup.plan.diff_unreadable", value: "\(diff.unreadable.count)")
                        }
                    }
                    Text("backup.plan.footer")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    ForEach(Array(plan.warnings.enumerated()), id: \.offset) { _, warning in
                        Text(warning)
                            .font(.footnote)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                    }
                    if !model.planIsCurrent {
                        Label("backup.plan.stale", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                            .accessibilityIdentifier("backup.planStale")
                    }
                }
            }

            Section("backup.section.history") {
                Button {
                    Task { await model.loadBackupHistory() }
                } label: {
                    Label("backup.action.load_history", systemImage: "clock.arrow.circlepath")
                }
                // Sandbox read only: no privileged acquire, so no
                // authorization gate on listing existing backups.
                .disabled(model.isLoadingHistory || model.isApplying || model.targetInstance == nil)
                .accessibilityIdentifier("backup.loadHistory")

                if model.isLoadingHistory {
                    ProgressView()
                }

                if let state = model.backupState {
                    if state.records.isEmpty {
                        Text("backup.history.empty")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.records) { record in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(record.name).font(.subheadline.weight(.medium))
                                Text(record.manifest.created, format: .dateTime)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(NSLocalizedString("backup.history.parts", comment: "")): \(record.manifest.parts.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(AppSizeFormatter.text(record.allocatedBytes))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if let skipped = record.manifest
                                    .skippedSpecialFiles,
                                   skipped > 0 {
                                    Text(String(
                                        format: NSLocalizedString(
                                            "backup.history.skipped_specials_format",
                                            comment: ""),
                                        skipped))
                                        .font(.caption2)
                                        .foregroundStyle(StatusTone.warning.foregroundColor)
                                }
                                if record.manifest.takenWhileChanging {
                                    Text("backup.history.changing")
                                        .font(.caption2)
                                        .foregroundStyle(StatusTone.warning.foregroundColor)
                                }
                            }
                            .accessibilityIdentifier("backup.history.\(record.id)")
                        }
                    }
                }
            }

            // Stay visible after a successful recovery (journal
            // gone, result present) and when the journal probe
            // itself failed; hiding then would erase the outcome.
            if model.hasActiveJournal || model.recoveryResult != nil
                || model.journalErrorMessage != nil {
            Section("backup.section.recovery") {
                if let journalError = model.journalErrorMessage {
                    Text(journalError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("backup.journalError")
                }
                LabeledContent("backup.journal.none") {
                    StatusBadge(
                        LocalizedStringKey(
                            model.hasActiveJournal ? "backup.journal.active" : "backup.journal.none"
                        ),
                        systemImage: model.hasActiveJournal ? "exclamationmark.triangle.fill" : "checkmark.circle",
                        tone: model.hasActiveJournal ? .critical : .positive
                    )
                }

                Button {
                    Task { await model.recoverInterruptedRestore() }
                } label: {
                    Label("backup.action.recover", systemImage: "arrow.uturn.backward.circle")
                }
                .disabled(model.isWorking || model.isApplying || model.requiresAuthorization)
                .accessibilityIdentifier("backup.recover")

                if let recovery = model.recoveryResult {
                    LabeledContent("backup.recovery.result", value: recovery.message)
                    if let fate = recovery.fate {
                        LabeledContent("backup.recovery.fate", value: fate.rawValue)
                    }
                    Text(
                        recovery.recovered
                            ? "backup.recovery.recovered"
                            : "backup.recovery.not_recovered"
                    )
                    .font(.footnote)
                    .foregroundStyle(recovery.recovered ? StatusTone.positive.foregroundColor : .secondary)
                }
            }

            }

            if model.hasModifiedConfiguration || model.plan != nil {
                Section {
                    Button(role: .destructive) {
                        model.discardDraft()
                    } label: {
                        Label("backup.action.discard", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(model.isApplying)
                    .accessibilityIdentifier("backup.discard")
                }
            }

            if model.isWorking || model.isApplying {
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                    Button(role: .destructive) {
                        model.cancelRunningWork()
                    } label: {
                        Label("backup.action.cancel", systemImage: "stop.circle")
                    }
                    .accessibilityIdentifier("backup.cancel")
                }
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("module.detail.dataBackup")
        .navigationTitle("module.c2.data_backup")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.hasPendingWrite || model.hasModifiedConfiguration {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(LocalizedStringKey(
                        model.outcome?.isFailure == true ? "backup.action.retry_apply" : "backup.action.apply"
                    )) {
                        Task { await model.apply() }
                    }
                    .disabled(!model.canApply || alertFailure != nil)
                    .accessibilityIdentifier("backup.apply")
                }
            }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.data, .folder, .zip, .archive],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { await model.chooseSource(url) }
            case .failure(let error):
                if !isUserCancelledError(error) {
                    model.setImportFailure(AppEngineMessage.text(error))
                }
            }
        }
        .task {
            await model.refreshJournalState()
            if model.isAuthorized, model.instances.isEmpty {
                await model.loadInstances(automatic: true)
            }
        }
        .onChange(of: model.draft.targetInstanceID) { _, targetID in
            if targetID != nil {
                Task { await model.loadBackupHistory(automatic: true) }
            }
        }
        .onChange(of: model.errorMessage) { _, failure in
            if let failure { alertFailure = failure }
        }
        .onChange(of: model.outcome) { _, outcome in
            switch outcome {
            case .partial(let message), .failure(let message):
                alertFailure = message
            case .info, .verified, .cancelled, nil:
                break
            }
        }
        .failureAlert(message: $alertFailure)
        .onDisappear {
            model.releaseSourceAccess()
        }
    }

    private func formatLabel(_ format: BackupSourceFormat) -> String {
        switch format {
        case .osmiumNative: return "Osmium"
        case .appsManagerADBK: return "Apps Manager (.adbk)"
        case .iconTweakFolder(let timestamp): return "IconTweak \(timestamp)"
        case .iconTweak2Archive: return "IconTweak2 Archive"
        case .iconTweak2Folder: return "IconTweak2 Folder"
        case .genericZip: return "ZIP"
        case .directory: return "Folder"
        }
    }
}

private extension DataBackupViewModel.Outcome {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}

// MARK: - Cleaner

public struct CleanerModuleView: View {
    private let container: AppContainer
    @State private var model: CleanerViewModel

    @State private var tempBytes: Int64 = 0
    @State private var isCleaningLocalTemp = false
    @State private var localTempSummary: String?
    @State private var localTempError: String?
    @State private var showCleanConfirmation = false
    @State private var alertFailure: String?

    public init(container: AppContainer) {
        self.container = container
        _model = State(initialValue: CleanerViewModel(service: container.appToolboxService))
    }

    private var crashLogToggleDisabled: Bool {
        if model.requiresAuthorization { return true }
        if case .unavailable = model.crashLogAvailability { return true }
        return false
    }

    public var body: some View {
        List {
            Section("cleaner.section.local_temp") {
                LabeledContent("cleaner.temp_size", value: ByteFormatter.format(tempBytes))

                if let localTempSummary {
                    Text(localTempSummary)
                        .font(.subheadline)
                        .foregroundStyle(StatusTone.positive.foregroundColor)
                        .accessibilityIdentifier("cleaner.localTempResult")
                }
                if let localTempError {
                    Text(localTempError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("cleaner.localTempError")
                }

                Button(role: .destructive) {
                    Task { await cleanLocalTemp() }
                } label: {
                    if isCleaningLocalTemp {
                        ProgressView()
                    } else {
                        Label("cleaner.action.clean_local_temp", systemImage: "trash")
                    }
                }
                .disabled(isCleaningLocalTemp)
                .accessibilityIdentifier("cleaner.cleanLocalTempButton")
            }

            if model.requiresAuthorization {
                Section {
                    AppAuthorizationRequiredRow(messageKey: "cleaner.authorization_required", identifier: "cleaner.authorizationRequired")
                }
            } else if model.authorizationUnverified {
                Section {
                    AppAuthorizationRequiredRow(messageKey: "cleaner.authorization_unverified", identifier: "cleaner.authorizationUnverified")
                }
            }

            if let errorMessage = model.errorMessage {
                Section("common.error") {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("cleaner.error")
                }
            }

            if let autoLoadError = model.autoLoadError {
                Section {
                    Label(autoLoadError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(StatusTone.warning.foregroundColor)
                        .accessibilityIdentifier("cleaner.autoLoadError")
                }
            }

            if let outcome = model.outcome {
                Section("common.results") {
                    CleanerOutcomeRow(outcome: outcome)
                }
            }

            Section("cleaner.section.device_scope") {
                Toggle("cleaner.include_crash_logs", isOn: $model.draft.includeCrashLogs)
                    .disabled(crashLogToggleDisabled || model.isScanning || model.isApplying)
                    .accessibilityIdentifier("cleaner.includeCrashLogs")
                if case .unavailable(let reason) = model.crashLogAvailability {
                    Text(String(
                        format: NSLocalizedString("cleaner.crash_logs.unavailable_format", comment: ""),
                        reason
                    ))
                    .font(.footnote)
                    .foregroundStyle(StatusTone.warning.foregroundColor)
                    .accessibilityIdentifier("cleaner.crashLogsUnavailable")
                }
                if model.isScanning {
                    CacheProgressRow(
                        progress: model.progress,
                        isCancelling: model.isCancelling)
                    Button(role: .destructive) {
                        model.cancelRunningWork()
                    } label: {
                        Text("cleaner.action.cancel")
                    }
                    .disabled(model.isCancelling)
                    .accessibilityIdentifier("cleaner.cancelScan")
                }
            }

            if model.scanIsStale, model.report != nil {
                Section {
                    Label("cleaner.scan.stale", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(StatusTone.warning.foregroundColor)
                        .accessibilityIdentifier("cleaner.scanStale")
                }
            }

            if let report = model.report {
                Section("cleaner.scan.summary") {
                    LabeledContent("cleaner.scan.reclaimable", value: AppSizeFormatter.text(report.totalReclaimableAllocatedBytes))
                    LabeledContent("cleaner.scan.summary", value: "\(report.checkedContainers)")
                    if report.limitedContainers > 0 {
                        LabeledContent("cleaner.scan.limited", value: "\(report.limitedContainers)")
                    }
                    if report.cancelled {
                        Text("cleaner.scan.cancelled")
                            .font(.footnote)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                    } else if !report.completed {
                        // Ran to the end with locked limited
                        // rows is not "scan interrupted": say
                        // it finished and what was skipped.
                        // Structured scope flag only — any
                        // unscanned scope (root denied, lease
                        // ended, crash logs/guests/identity
                        // unchecked, invalid custom target)
                        // must never read as finished, however
                        // many limited rows also exist.
                        if report.limitedContainers > 0,
                           !report.hasUnscannedScope {
                            Text(String(
                                format: NSLocalizedString(
                                    "cleaner.scan.completed_with_limited_format",
                                    comment: ""),
                                Int64(report.limitedContainers),
                                Int64(report.cleanableEntryCount)))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("cleaner.scan.incomplete")
                                .font(.footnote)
                                .foregroundStyle(
                                    StatusTone.warning.foregroundColor)
                        }
                    }
                    ForEach(report.notes, id: \.self) { note in
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("cleaner.section.results") {
                if model.report == nil && model.isScanning {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("cleaner.scanning")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if model.report == nil {
                    Text("cleaner.empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if model.entries.isEmpty {
                    Text("cleaner.empty.none")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    // Limited/unknown rows are locked and
                    // grouped at the bottom (0.3.9): visible
                    // and counted, but they no longer sit in
                    // the selectable list sorted by size.
                    ForEach(model.entries.filter { !$0.limited }) { entry in
                        CleanerEntryRow(
                            entry: entry,
                            isSelected: model.isSelected(entry)
                        ) {
                            model.toggleSelection(entry)
                        }
                        .accessibilityIdentifier("cleaner.entry.\(entry.id)")
                    }
                    let limitedEntries = model.entries.filter(\.limited)
                    if !limitedEntries.isEmpty {
                        DisclosureGroup {
                            ForEach(limitedEntries) { entry in
                                CleanerEntryRow(
                                    entry: entry,
                                    isSelected: false
                                ) {}
                                .accessibilityIdentifier(
                                    "cleaner.entry.\(entry.id)")
                            }
                        } label: {
                            Text(String(
                                format: NSLocalizedString(
                                    "cleaner.section.limited_format",
                                    comment: ""),
                                Int64(limitedEntries.count)))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("cleaner.limitedGroup")
                    }
                }
            }

            if !model.entries.isEmpty {
                Section {
                    LabeledContent(
                        "cleaner.dryrun.entries",
                        value: "\(model.selectedEntries.count) · \(AppSizeFormatter.text(model.dryRunAllocatedBytes))"
                    )
                    HStack {
                        // Two buttons in one List row: without
                        // .borderless the whole row is one tap
                        // target and both actions fire together.
                        Button("cleaner.action.select_all") {
                            model.selectAllSelectable()
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("cleaner.selectAll")
                        Spacer()
                        Button("cleaner.action.clear_selection", role: .destructive) {
                            model.clearSelection()
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("cleaner.clearSelection")
                    }
                }
            }

            if let result = model.lastCleanResult {
                Section("cleaner.result.deleted_items") {
                    LabeledContent("cleaner.result.deleted_items", value: "\(result.deletedItemCount)")
                    LabeledContent("cleaner.result.freed", value: AppSizeFormatter.text(result.deletedAllocatedBytes))
                    LabeledContent("cleaner.result.cleaned_entries", value: "\(result.cleanedEntryIDs.count)")
                    if !result.skippedExcludedIDs.isEmpty {
                        LabeledContent("cleaner.result.skipped_excluded", value: "\(result.skippedExcludedIDs.count)")
                    }
                    if !result.skippedInvalidIDs.isEmpty {
                        LabeledContent("cleaner.result.skipped_invalid", value: "\(result.skippedInvalidIDs.count)")
                    }
                    ForEach(result.failures.indices, id: \.self) { index in
                        let failure = result.failures[index]
                        VStack(alignment: .leading, spacing: 2) {
                            Text(failure.path)
                                .font(.caption.monospaced())
                                .lineLimit(2)
                            Text(failure.reason)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                        .accessibilityIdentifier("cleaner.failure.\(failure.entryID)")
                    }
                }
            }

            if model.hasPendingWrite || model.hasModifiedConfiguration {
                Section {
                    Button(role: .destructive) {
                        model.discardDraft()
                    } label: {
                        Label("cleaner.action.discard", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(model.isApplying)
                    .accessibilityIdentifier("cleaner.discard")
                }
            }

            if model.isApplying {
                Section {
                    CacheProgressRow(
                        progress: model.progress,
                        isCancelling: model.isCancelling)
                    Button(role: .destructive) {
                        model.cancelRunningWork()
                    } label: {
                        Label("cleaner.action.cancel", systemImage: "stop.circle")
                    }
                    .disabled(model.isCancelling)
                    .accessibilityIdentifier("cleaner.cancelApply")
                }
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("module.detail.cleaner")
        // Structured: leaving cancels; route change re-runs.
        .task(id: SystemAccessRouteStore.shared.route) {
            await model.scanIfNeeded()
        }
        .navigationTitle("module.c3.cleaner")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if model.hasPendingWrite {
                    Button(LocalizedStringKey(
                        model.outcome?.isFailure == true ? "cleaner.action.retry_apply" : "cleaner.action.apply"
                    )) {
                        showCleanConfirmation = true
                    }
                    .disabled(!model.canApply || isCleaningLocalTemp
                        || model.isScanning || model.isApplying
                        || alertFailure != nil)
                    .accessibilityIdentifier("cleaner.apply")
                }
                // Manual rescan, WQFiles-style text button. Auto-scan
                // on entry covers the first pass (5-minute cache).
                Button {
                    Task { await model.scan() }
                } label: {
                    if model.isScanning {
                        ProgressView()
                    } else {
                        Text("cleaner.action.scan")
                    }
                }
                .disabled(model.isScanning || model.isApplying || model.requiresAuthorization)
                .accessibilityIdentifier("cleaner.scan")
            }
        }
        .confirmationDialog(
            "cleaner.confirm.title",
            isPresented: $showCleanConfirmation,
            titleVisibility: .visible
        ) {
            Button("cleaner.confirm.delete", role: .destructive) {
                Task { await model.apply() }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text(
                String(
                    format: NSLocalizedString("cleaner.confirm.message_format", comment: ""),
                    Int64(model.selectedEntries.count),
                    AppSizeFormatter.text(model.dryRunAllocatedBytes)
                )
            )
        }
        .task {
            await refreshTempSize()
        }
        .onChange(of: model.errorMessage) { _, failure in
            if let failure { alertFailure = failure }
        }
        // Partial clean/scan failures live only in outcome (writing
        // them to errorMessage too would duplicate the inline row).
        .onChange(of: model.outcome) { _, outcome in
            switch outcome {
            case .partial(let message), .failure(let message):
                alertFailure = message
            case .info, .verified, .cancelled, nil:
                break
            }
        }
        .onChange(of: localTempError) { _, failure in
            if let failure { alertFailure = failure }
        }
        .failureAlert(message: $alertFailure)
    }

    private func refreshTempSize() async {
        if let breakdown = try? await container.documentFileService.workspaceBreakdown() {
            tempBytes = breakdown.temporaryBytes
        }
    }

    private func cleanLocalTemp() async {
        isCleaningLocalTemp = true
        localTempError = nil
        defer { isCleaningLocalTemp = false }

        do {
            let result = try await container.documentFileService.clearTemporaryDirectory()
            localTempSummary = String(
                format: NSLocalizedString("cleaner.result_format", comment: ""),
                result.removedCount,
                ByteFormatter.format(result.freedBytes)
            )
            await refreshTempSize()
            await container.refreshStorageUsage()
        } catch {
            localTempError = error.localizedDescription
        }
    }
}

private struct CleanerEntryRow: View {
    let entry: CacheScanEntry
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(entryTitle)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let bundleID = entry.bundleID {
                        Text(bundleID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        StatusBadge(kindLabel, tone: .neutral)
                        if entry.excluded {
                            StatusBadge("cleaner.entry.excluded", tone: .critical)
                        }
                        if entry.limited {
                            StatusBadge("cleaner.entry.limited", tone: .warning)
                        }
                        if entry.hardLinkDuplicatesSkipped > 0 {
                            Text("\(NSLocalizedString("cleaner.entry.hardlinks", comment: "")): \(entry.hardLinkDuplicatesSkipped)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(AppSizeFormatter.text(entry.totalAllocatedBytes))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !entry.cacheKnown || !entry.tempKnown {
                        Text("cleaner.entry.partial")
                            .font(.caption2)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                    }
                }
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(entry.excluded || entry.limited
            || !entry.identityVerified)
    }

    private var entryTitle: String {
        // Unknown containers: localized label + short UUID
        // (the entry itself carries the full UUID).
        guard !entry.identityVerified else {
            return entry.displayName
        }
        return String(
            format: NSLocalizedString(
                "cleaner.entry.unknown_container_format",
                comment: ""),
            String((entry.bundleID ?? entry.displayName)
                .prefix(8)))
    }

    private var kindLabel: LocalizedStringKey {
        switch entry.kind {
        case .appCacheAndTemp: return "cleaner.entry.cache"
        case .customDirectory, .customFile: return "cleaner.entry.custom"
        case .crashLogs: return "cleaner.entry.crash"
        }
    }
}

private extension CleanerViewModel.Outcome {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}


/// Determinate bar only when the engine reported a real
/// completed/total; indeterminate stages show a spinner and
/// stage text, never a fabricated percentage (0.3.9).
struct CacheProgressRow: View {
    let progress: CacheOperationProgress?
    let isCancelling: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if progress?.isDeterminate != true {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(stageText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let progress, progress.isDeterminate,
                   let completed = progress.completed,
                   let total = progress.total {
                    Text("\(completed) / \(total)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let progress, progress.isDeterminate,
               let completed = progress.completed,
               let total = progress.total {
                ProgressView(
                    value: Double(completed), total: Double(total))
                    // Stage switch resets the count; a new
                    // identity stops the bar animating backwards.
                    .id(progress.stage)
            }
            if let label = progress?.currentLabel, !label.isEmpty {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if let bytes = progress?.bytesSoFar, bytes > 0 {
                Text(String(
                    format: NSLocalizedString(
                        progress?.stage == .cleaningEntries
                            ? "cleaner.progress.deleted_format"
                            : "cleaner.progress.reclaimable_format",
                        comment: ""),
                    AppSizeFormatter.text(bytes)))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityIdentifier("cleaner.progress")
    }

    private var stageText: String {
        if isCancelling {
            if let progress, progress.isDeterminate,
               let completed = progress.completed,
               let total = progress.total {
                return String(
                    format: NSLocalizedString(
                        "cleaner.progress.cancelling_format",
                        comment: ""),
                    Int64(completed), Int64(total))
            }
            return NSLocalizedString(
                "cleaner.progress.cancelling", comment: "")
        }
        guard let progress else {
            return NSLocalizedString("cleaner.scanning", comment: "")
        }
        let stageKey: String
        switch progress.stage {
        case .acquiringAuthorization:
            stageKey = "cleaner.progress.acquiring"
        case .listingContainers:
            stageKey = "cleaner.progress.listing"
        case .identifyingContainers:
            stageKey = "cleaner.progress.identifying"
        case .measuringCaches:
            stageKey = "cleaner.progress.measuring"
        case .scanningCustomTargets:
            stageKey = "cleaner.progress.custom"
        case .scanningCrashLogs:
            stageKey = "cleaner.progress.crash_logs"
        case .cleaningEntries:
            stageKey = "cleaner.progress.cleaning"
        case .verifyingRescan:
            stageKey = "cleaner.progress.verifying"
        }
        let stage = NSLocalizedString(stageKey, comment: "")
        if let step = progress.stepIndex,
           let count = progress.stepCount {
            return String(
                format: NSLocalizedString(
                    "cleaner.progress.step_format", comment: ""),
                Int64(step), Int64(count), stage)
        }
        return stage
    }
}
