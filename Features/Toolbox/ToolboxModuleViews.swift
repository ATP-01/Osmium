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

// MARK: - App Directory

public struct AppDirectoryModuleView: View {
    private let container: AppContainer
    @State private var model: AppDirectoryViewModel
    @State private var alertFailure: String?

    public init(container: AppContainer) {
        self.container = container
        _model = State(initialValue: AppDirectoryViewModel(service: container.appToolboxService))
    }

    public var body: some View {
        List {
            if model.requiresAuthorization {
                Section {
                    AppAuthorizationRequiredRow(messageKey: "apps.authorization_required", identifier: "apps.authorizationRequired")
                }
            } else if model.authorizationUnverified {
                Section {
                    AppAuthorizationRequiredRow(messageKey: "apps.authorization_unverified", identifier: "apps.authorizationUnverified")
                }
            }

            Section("apps.section.discovery") {
                LabeledContent("apps.backend_status") {
                    StatusBadge(
                        LocalizedStringKey(
                            model.requiresAuthorization
                                ? "apps.status.not_configured"
                                : (model.authorizationUnverified ? "apps.status.unverified" : "apps.status.authorized")
                        ),
                        systemImage: model.authorizationUnverified || model.requiresAuthorization ? "lock.fill" : "checkmark.seal.fill",
                        tone: model.authorizationUnverified || model.requiresAuthorization ? .warning : .positive
                    )
                }

                Button {
                    Task { await model.scan(measureSizes: false) }
                } label: {
                    Label("apps.action.scan", systemImage: "magnifyingglass")
                }
                .disabled(model.isScanning || model.requiresAuthorization)
                .accessibilityIdentifier("apps.scan")

                Button {
                    Task { await model.scan(measureSizes: true) }
                } label: {
                    Label("apps.action.scan_with_sizes", systemImage: "internaldrive")
                }
                .disabled(model.isScanning || model.requiresAuthorization)
                .accessibilityIdentifier("apps.scanWithSizes")

                if model.isScanning {
                    Button(role: .destructive) {
                        model.cancelRunningWork()
                    } label: {
                        Label("apps.action.cancel", systemImage: "stop.circle")
                    }
                    .accessibilityIdentifier("apps.cancelScan")
                }

                if model.isScanning {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            }

            if let errorMessage = model.errorMessage {
                Section("common.error") {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("apps.error")
                }
            }

            if let snapshot = model.snapshot {
                Section("common.details") {
                    LabeledContent("apps.summary.instances", value: "\(snapshot.entries.count)")
                    LabeledContent("apps.summary.native", value: "\(model.nativeCount)")
                    LabeledContent("apps.summary.livecontainer", value: "\(model.liveContainerCount)")
                    LabeledContent(
                        "apps.summary.backed_up",
                        value: "\(snapshot.entries.filter(\.hasBackup).count)"
                    )
                    LabeledContent("apps.summary.scanned_at") {
                        Text(snapshot.refreshedAt, format: .dateTime.month().day().hour().minute())
                            .foregroundStyle(.secondary)
                    }
                }

                if model.isPartialScan {
                    Section {
                        Label("apps.partial_scan", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                            .accessibilityIdentifier("apps.partialScan")
                    }
                }
            }

            Section("apps.section.preferences") {
                Picker("apps.sort_by", selection: $model.sortOption) {
                    Text("apps.sort.size_desc").tag(AppDirectoryViewModel.SortOption.sizeDescending)
                    Text("apps.sort.name_asc").tag(AppDirectoryViewModel.SortOption.nameAscending)
                }
                .accessibilityIdentifier("apps.sort")

                Picker("apps.source_filter", selection: $model.sourceFilter) {
                    Text("apps.source.all").tag(AppDirectoryViewModel.SourceFilter.all)
                    Text("apps.source.native").tag(AppDirectoryViewModel.SourceFilter.native)
                    Text("apps.source.livecontainer").tag(AppDirectoryViewModel.SourceFilter.liveContainer)
                }
                .accessibilityIdentifier("apps.sourceFilter")

                Toggle("apps.filter.only_backed_up", isOn: $model.onlyBackedUp)
                    .accessibilityIdentifier("apps.onlyBackedUp")
            }

            Section("common.results") {
                if model.snapshot == nil {
                    Text("apps.empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if model.entries.isEmpty {
                    Text("apps.empty.filtered")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.entries) { entry in
                        Button {
                            Task { await model.loadDetail(for: entry) }
                        } label: {
                            AppDirectoryEntryRow(entry: entry)
                        }
                        .buttonStyle(.plain)
                        // Detail sheet over a running scan would cover
                        // the scan-failure alert and stick its queue.
                        .disabled(model.isScanning || model.isLoadingDetail)
                        .accessibilityIdentifier("apps.entry.\(entry.id)")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $model.searchText, prompt: Text("apps.search.prompt"))
        .accessibilityIdentifier("module.detail.appDirectory")
        .navigationTitle("module.c1.apps")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: Binding(
            get: { model.detail },
            set: { if $0 == nil { model.clearDetail() } }
        )) { detail in
            AppInstanceDetailSheet(detail: detail)
        }
        // Scan/detail failures alert like every other surface;
        // scan and detail loads clear errorMessage first, so a
        // repeat identical failure re-alerts. No auto-scan on
        // entry, and scan stays disabled without authorization.
        .onChange(of: model.errorMessage) { _, failure in
            if let failure { alertFailure = failure }
        }
        .failureAlert(message: $alertFailure)
    }
}

private struct AppDirectoryEntryRow: View {
    let entry: AppCatalogEntry

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.instance.origin.isLiveContainer ? "shippingbox.fill" : "app.dashed")
                .font(.body.weight(.medium))
                .foregroundStyle(entry.instance.origin.isLiveContainer ? Color.orange : Color.accentColor)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.instance.displayName)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(entry.instance.bundleID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    StatusBadge(
                        LocalizedStringKey(
                            entry.instance.origin.isLiveContainer
                                ? "apps.origin.livecontainer"
                                : "apps.origin.native"
                        ),
                        tone: entry.instance.origin.isLiveContainer ? .warning : .neutral
                    )
                    if let lcName = entry.instance.origin.liveContainerName {
                        Text(lcName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 3) {
                Text(entry.sizeKnown
                     ? AppSizeFormatter.text(entry.allocatedSizeBytes)
                     : NSLocalizedString("apps.size.unknown", comment: ""))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                StatusBadge(
                    LocalizedStringKey(entry.hasBackup ? "apps.badge.backup" : "apps.badge.no_backup"),
                    tone: entry.hasBackup ? .positive : .neutral
                )
            }
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }
}

private struct AppInstanceDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let detail: AppDirectoryViewModel.InstanceDetail

    var body: some View {
        NavigationStack {
            List {
                Section("apps.detail.identity") {
                    if let identity = detail.identity {
                        Label("apps.detail.identity_ok", systemImage: "checkmark.seal.fill")
                            .font(.subheadline)
                            .foregroundStyle(StatusTone.positive.foregroundColor)
                        LabeledContent("apps.detail.device", value: "\(identity.device)")
                        LabeledContent("apps.detail.inode", value: "\(identity.inode)")
                    } else {
                        Label("apps.detail.identity_failed", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                        if let identityError = detail.identityError {
                            Text(identityError)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("apps.detail.identityError")
                        }
                    }

                    LabeledContent("apps.origin.instance", value: detail.entry.instance.instanceID)
                    LabeledContent("apps.origin.host", value: detail.entry.instance.hostID)
                    LabeledContent("apps.detail.metadata_source", value: detail.entry.instance.metadataSource.rawValue)
                    LabeledContent("apps.detail.container_path") {
                        Text(detail.entry.instance.dataContainerPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                    if let bundlePath = detail.entry.instance.bundlePath {
                        LabeledContent("apps.detail.bundle_path") {
                            Text(bundlePath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("apps.detail.protected_entries") {
                    ForEach(detail.entry.instance.protectedEntryNames.sorted(), id: \.self) { name in
                        Text(name).font(.caption.monospaced())
                    }
                    ForEach(detail.entry.instance.standardDataSubdirectories, id: \.self) { dir in
                        LabeledContent("apps.detail.standard_dirs", value: dir)
                            .font(.caption)
                    }
                }

                if !detail.entry.instance.appGroupPaths.isEmpty {
                    Section("apps.detail.groups") {
                        ForEach(detail.entry.instance.appGroupPaths.keys.sorted(), id: \.self) { groupID in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(groupID).font(.caption.monospaced())
                                if let path = detail.entry.instance.appGroupPaths[groupID] {
                                    Text(path)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                if !detail.entry.instance.extensionPaths.isEmpty {
                    Section("apps.detail.extensions") {
                        ForEach(detail.entry.instance.extensionPaths, id: \.self) { path in
                            Text(path).font(.caption.monospaced())
                        }
                    }
                }

                if detail.usage == nil, let usageError = detail.usageError {
                    Section("apps.detail.usage") {
                        Text(usageError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("apps.detail.usageError")
                    }
                }

                if let usage = detail.usage {
                    Section("apps.detail.usage") {
                        LabeledContent("apps.size.allocated", value: AppSizeFormatter.text(usage.totalAllocatedBytes))
                        LabeledContent("apps.size.logical", value: AppSizeFormatter.text(usage.totalLogicalBytes))
                        LabeledContent("apps.detail.usage_files", value: "\(usage.totalFiles)")
                        LabeledContent("apps.detail.usage_dirs", value: "\(usage.totalDirectories)")
                        LabeledContent("apps.detail.usage_symlinks", value: "\(usage.totalSymlinks)")
                        LabeledContent("apps.detail.usage_hardlinks", value: "\(usage.hardLinkDuplicatesSkipped)")
                        LabeledContent("apps.detail.usage_inaccessible", value: "\(usage.inaccessibleCount)")
                        if !usage.completed {
                            Text("apps.detail.usage_incomplete")
                                .font(.footnote)
                                .foregroundStyle(StatusTone.warning.foregroundColor)
                        }
                    }

                    if !usage.largestFiles.isEmpty {
                        Section("apps.detail.largest") {
                            ForEach(usage.largestFiles.prefix(10)) { item in
                                HStack {
                                    Text(item.name)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(AppSizeFormatter.text(item.allocatedBytes))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("apps.detail.backups") {
                    if let historyError = detail.historyError {
                        Text("\(NSLocalizedString("apps.detail.backups_error", comment: "")) \(historyError)")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else if let state = detail.backupState, state.hasBackup {
                        ForEach(state.records) { record in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(record.name).font(.subheadline.weight(.medium))
                                Text(record.manifest.created, format: .dateTime)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(NSLocalizedString("apps.detail.backup_parts", comment: "")): \(record.manifest.parts.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let reason = record.manifest.reason {
                                    Text("\(NSLocalizedString("apps.detail.backup_reason", comment: "")): \(reason)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Text(AppSizeFormatter.text(record.allocatedBytes))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityIdentifier("apps.backup.\(record.id)")
                        }
                    } else {
                        Text("apps.detail.backups_empty")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("apps.detail.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("apps.detail.close") { dismiss() }
                        .accessibilityIdentifier("apps.detail.close")
                }
            }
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

            if let outcome = model.outcome {
                Section("common.results") {
                    AppOutcomeRow(outcome: outcome)
                }
            }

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
                Picker("backup.operation", selection: Binding(
                    get: { model.draft.operation },
                    set: { model.setOperation($0) }
                )) {
                    Text("backup.operation.create").tag(DataBackupViewModel.WriteOperation.createBackup)
                    Text("backup.operation.restore").tag(DataBackupViewModel.WriteOperation.restore)
                }
                .accessibilityIdentifier("backup.operationPicker")

                TextField("backup.default_note", text: $model.draft.note)
                    .accessibilityIdentifier("backup.note")

                Toggle("backup.tolerate_changing_source", isOn: $model.draft.tolerateChangingSource)
                    .accessibilityIdentifier("backup.tolerateChangingSource")

                if model.draft.operation == .restore {
                    Picker("backup.restore_mode", selection: $model.draft.mergeSemantics) {
                        Text("backup.merge.preserve_extra").tag(BackupMergeSemantics.preserveExtra)
                        Text("backup.merge.replace_parts").tag(BackupMergeSemantics.replaceParts)
                        Text("backup.merge.exact_restore").tag(BackupMergeSemantics.exactRestore)
                    }
                    .accessibilityIdentifier("backup.mergeSemantics")

                    Toggle("backup.keep_safety", isOn: $model.draft.keepSafetyBackupAfterSuccess)
                        .accessibilityIdentifier("backup.keepSafety")

                    if model.availableGroups.isEmpty {
                        Text("backup.groups.none")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.availableGroups, id: \.self) { groupID in
                            Toggle(groupID, isOn: Binding(
                                get: { model.draft.selectedGroups.contains(groupID) },
                                set: { _ in model.toggleGroup(groupID) }
                            ))
                            .accessibilityIdentifier("backup.group.\(groupID)")
                        }
                    }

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
                .disabled(model.isWorking || model.isApplying || model.targetInstance == nil || model.requiresAuthorization)
                .accessibilityIdentifier("backup.loadHistory")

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

            Section("backup.section.recovery") {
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

            Section("backup.section.local_versions") {
                NavigationLink(value: AppRoute.versionLibrary(assetID: nil)) {
                    ModuleRow(
                        "versions.title",
                        systemImage: "clock.arrow.circlepath",
                        tint: .green,
                        trailingText: "\(container.versions.count)"
                    )
                }
                .accessibilityIdentifier("backup.versionLibrary")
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

            if let outcome = model.outcome {
                Section("common.results") {
                    CleanerOutcomeRow(outcome: outcome)
                }
            }

            Section("cleaner.section.device_scope") {
                Toggle("cleaner.include_crash_logs", isOn: $model.draft.includeCrashLogs)
                    .disabled(crashLogToggleDisabled)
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

                Picker("cleaner.minimum_bytes", selection: $model.draft.minimumDisplayBytes) {
                    Text("cleaner.minimum_bytes.none").tag(UInt64(0))
                    Text("≥ 1 MB").tag(UInt64(1_048_576))
                    Text("≥ 10 MB").tag(UInt64(10_485_760))
                    Text("≥ 50 MB").tag(UInt64(52_428_800))
                }
                .accessibilityIdentifier("cleaner.minimumBytes")

                Button {
                    Task { await model.scan() }
                } label: {
                    Label(
                        LocalizedStringKey(
                            model.report == nil ? "cleaner.action.scan" : "cleaner.action.rescan"
                        ),
                        systemImage: "magnifyingglass"
                    )
                }
                .disabled(model.isScanning || model.isApplying || model.requiresAuthorization)
                .accessibilityIdentifier("cleaner.scan")

                if model.isScanning {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                    Button(role: .destructive) {
                        model.cancelRunningWork()
                    } label: {
                        Label("cleaner.action.cancel", systemImage: "stop.circle")
                    }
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

            if !model.knownBundleIDs.isEmpty {
                Section("cleaner.exclusions") {
                    ForEach(model.knownBundleIDs, id: \.self) { bundleID in
                        Toggle(bundleID, isOn: Binding(
                            get: { !model.isBundleExcluded(bundleID) },
                            set: { _ in model.toggleExcludedBundle(bundleID) }
                        ))
                        .accessibilityIdentifier("cleaner.exclude.\(bundleID)")
                    }
                }
            }

            if let report = model.report {
                Section("cleaner.scan.summary") {
                    LabeledContent("cleaner.scan.summary", value: "\(report.checkedContainers)")
                    LabeledContent("cleaner.scan.limited", value: "\(report.limitedContainers)")
                    LabeledContent("cleaner.scan.excluded", value: "\(report.excludedCount)")
                    LabeledContent("cleaner.scan.reclaimable", value: AppSizeFormatter.text(report.totalReclaimableAllocatedBytes))
                    if report.cancelled {
                        Text("cleaner.scan.cancelled")
                            .font(.footnote)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                    } else if !report.completed {
                        Text("cleaner.scan.incomplete")
                            .font(.footnote)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                    }
                    ForEach(report.notes, id: \.self) { note in
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("cleaner.section.results") {
                if model.report == nil {
                    Text("cleaner.empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if model.entries.isEmpty {
                    Text("cleaner.empty.none")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.entries) { entry in
                        CleanerEntryRow(
                            entry: entry,
                            isSelected: model.isSelected(entry)
                        ) {
                            model.toggleSelection(entry)
                        }
                        .accessibilityIdentifier("cleaner.entry.\(entry.id)")
                    }
                }
            }

            if !model.entries.isEmpty {
                Section("cleaner.dryrun.title") {
                    LabeledContent("cleaner.dryrun.entries", value: "\(model.selectedEntries.count)")
                    LabeledContent("cleaner.dryrun.allocated", value: AppSizeFormatter.text(model.dryRunAllocatedBytes))
                    LabeledContent("cleaner.dryrun.logical", value: AppSizeFormatter.text(model.dryRunLogicalBytes))
                    Text("cleaner.dryrun.footer")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Button {
                        model.selectAllSelectable()
                    } label: {
                        Label("cleaner.action.select_all", systemImage: "checkmark.circle")
                    }
                    .accessibilityIdentifier("cleaner.selectAll")

                    Button(role: .destructive) {
                        model.clearSelection()
                    } label: {
                        Label("cleaner.action.clear_selection", systemImage: "xmark.circle")
                    }
                    .accessibilityIdentifier("cleaner.clearSelection")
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
                    ProgressView()
                        .frame(maxWidth: .infinity)
                    Button(role: .destructive) {
                        model.cancelRunningWork()
                    } label: {
                        Label("cleaner.action.cancel", systemImage: "stop.circle")
                    }
                    .accessibilityIdentifier("cleaner.cancelApply")
                }
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("module.detail.cleaner")
        .task { await model.refreshCrashLogAvailability() }
        .navigationTitle("module.c3.cleaner")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.hasPendingWrite || model.hasModifiedConfiguration {
                ToolbarItem(placement: .topBarTrailing) {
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
                    Text(entry.displayName)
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
        .disabled(entry.excluded || entry.limited)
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
