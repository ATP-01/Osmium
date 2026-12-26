import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - System Access

public struct SystemAccessModuleView: View {
    @State private var model: SystemAccessViewModel

    public init(container: AppContainer) {
        _model = State(initialValue: SystemAccessViewModel(
            routes: .shared,
            hasActiveTasks: { [weak container] in (container?.activeTaskCount ?? 0) > 0 }
        ))
    }

    private var routeSelection: Binding<String> {
        Binding(
            get: { model.draftRoute.rawValue },
            set: { value in
                if let route = AccessRoute(rawValue: value),
                   route == .auto || route == .hotd0g {
                    model.draftRoute = route
                }
            }
        )
    }

    public var body: some View {
        Form {
            Section("system_access.section.routing") {
                // Only routes that can actually work on this device
                // are offered: worse_query / container_manager are
                // unavailable on iOS 27.3.1 (hotd0g is the usable
                // backend), so they are hidden instead of selectable
                // dead ends.
                Picker("system_access.backend_strategy", selection: routeSelection) {
                    Text("system_access.strategy.auto").tag(AccessRoute.auto.rawValue)
                    Text("hotd0g").tag(AccessRoute.hotd0g.rawValue)
                }
                .accessibilityIdentifier("systemAccess.routePicker")

                LabeledContent("system_access.active_route", value: model.appliedRouteDisplay)
                if model.dirty {
                    Button("system_access.action.discard_route") {
                        model.discardRouteChange()
                    }
                }
                if let error = model.errorMessage {
                    Text(error).foregroundStyle(.red)
                }
                if let message = model.message {
                    Text(message).foregroundStyle(.green)
                }
            }

            Section("system_access.section.bridge_status") {
                LabeledContent("hotd0g", value: statusText("hotd0gSupported"))
                LabeledContent("system_access.mg_race", value: statusText("mobileGestaltNeedsRace"))
                Button {
                    model.refreshStatus()
                } label: {
                    Label("system_access.action.refresh_status", systemImage: "arrow.clockwise")
                }
            }
        }
        .task { model.refreshAppliedRoute() }
        .accessibilityIdentifier("module.detail.systemAccess")
        .navigationTitle("module.e2.system_access")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.dirty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("system_access.action.apply_route") {
                        model.applyRoute()
                    }
                    .disabled(!model.canApply)
                    .accessibilityIdentifier("systemAccess.applyRoute")
                }
            }
        }
    }

    private func statusText(_ key: String) -> String {
        guard let value = model.status[key] else {
            return NSLocalizedString("system_access.status.unknown", comment: "")
        }
        switch value.lowercased() {
        case "1", "true", "yes":
            return NSLocalizedString("system_access.status.yes", comment: "")
        case "0", "false", "no":
            return NSLocalizedString("system_access.status.no", comment: "")
        default:
            return value
        }
    }
}

// MARK: - Pairing & Diagnostics

/// Pairing/console UI removed 0.3.5 (Yuhao): the pairing session,
/// console relay and their view models stay in the codebase for a
/// future return; only the entry sections are gone.
public struct PairingDiagnosticsModuleView: View {
    private let container: AppContainer

    @State private var model: PairingDiagnosticsViewModel
    @State private var connectivityModel: ConnectivityDiagnosticsViewModel

    public init(container: AppContainer) {
        self.container = container
        _model = State(initialValue: PairingDiagnosticsViewModel(
            session: container.pairingSession,
            documentsRootURL: container.documentsRootURL,
            runRecoveryScan: { await container.runRecoveryScan() }
        ))
        _connectivityModel = State(initialValue: ConnectivityDiagnosticsViewModel(
            engine: container.connectivityDiagnosticsEngine,
            consoleController: container.connectivityConsoleController,
            sessionLog: container.connectivitySessionLog,
            pairingSession: container.pairingSession
        ))
    }

    public var body: some View {
        Form {
            Section("diagnostics.section.local_checks") {
                LabeledContent("diagnostics.check.documents") {
                    if let documentsWritable = model.documentsWritable {
                        StatusBadge(
                            documentsWritable ? "diagnostics.status.passed" : "diagnostics.status.failed",
                            systemImage: documentsWritable ? "checkmark.circle.fill" : "xmark.circle.fill",
                            tone: documentsWritable ? .positive : .critical
                        )
                    } else {
                        Text("diagnostics.status.unchecked")
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent("home.recovery_status") {
                    if !container.blockedJournals.isEmpty {
                        StatusBadge("recovery.status.blocked", systemImage: "exclamationmark.triangle.fill", tone: .critical)
                    } else if model.recoveryScanState == .completed {
                        StatusBadge("recovery.status.clean", systemImage: "checkmark.shield.fill", tone: .positive)
                    } else if model.recoveryScanState == .failed {
                        StatusBadge("recovery.status.failed", systemImage: "xmark.shield.fill", tone: .critical)
                            .accessibilityIdentifier("diagnostics.recoveryFailed")
                    } else {
                        // Entry checks skip the journal scan; an
                        // empty blocked list then proves nothing.
                        StatusBadge("recovery.status.not_scanned", systemImage: "questionmark.shield", tone: .neutral)
                            .accessibilityIdentifier("diagnostics.recoveryNotScanned")
                    }
                }

                if let lastCheckDate = model.lastCheckDate {
                    LabeledContent("diagnostics.last_checked") {
                        Text(lastCheckDate, format: .dateTime.hour().minute().second())
                            .foregroundStyle(.secondary)
                    }
                }
                if let localCheckError = model.localCheckError {
                    Text(localCheckError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                Button {
                    Task { await model.runLocalChecks() }
                } label: {
                    if model.isChecking {
                        ProgressView()
                    } else {
                        Label("diagnostics.action.run_local", systemImage: "play.circle")
                    }
                }
                .disabled(model.isChecking)
                .accessibilityIdentifier("diagnostics.runLocalButton")
            }

            ConnectivityQuickChecksSection(model: connectivityModel)

            Section {
                NavigationLink {
                    AdvancedConnectivityDiagnosticsView(model: connectivityModel)
                } label: {
                    Label("diagnostics.advanced.title", systemImage: "network.badge.shield.half.filled")
                }
                .accessibilityIdentifier("diagnostics.advancedLink")
            }
        }
        .accessibilityIdentifier("module.detail.pairingDiagnostics")
        .navigationTitle("module.e3.pairing_diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await model.load()
            await connectivityModel.load()
            // Entry must not trigger a recovery scan (journal walk)
            // or other heavy work: tapping this row crashed on
            // device. The button runs the full local checks.
            await model.runLocalChecks(includeRecoveryScan: false)
        }
    }
}

// MARK: - Shortcuts & Share

public struct ShortcutsShareModuleView: View {
    @State private var model: ShortcutsShareViewModel
    @State private var entryPendingRemoval: ImportInboxEntry?
    @State private var showFileActionConfirmation = false
    @State private var showAttachmentImporter = false

    public init(container: AppContainer) {
        _model = State(initialValue: ShortcutsShareViewModel(
            policyStore: container.intentPolicyStore,
            dispatcher: container.intentDispatcher,
            inboxes: container.importInboxes,
            documentsRootURL: container.documentsRootURL
        ))
    }

    public var body: some View {
        Form {
            Section {
                Toggle("shortcuts.allow_read", isOn: Binding(
                    get: { model.draftPolicy.allowReadFiles },
                    set: { model.draftPolicy.allowReadFiles = $0 }
                ))
                .accessibilityIdentifier("shortcuts.allowRead")
                Toggle("shortcuts.allow_write", isOn: Binding(
                    get: { model.draftPolicy.allowChangeFiles },
                    set: { model.draftPolicy.allowChangeFiles = $0 }
                ))
                .accessibilityIdentifier("shortcuts.allowWrite")
                Toggle("shortcuts.allow_delete", isOn: Binding(
                    get: { model.draftPolicy.allowDeleting },
                    set: { model.draftPolicy.allowDeleting = $0 }
                ))
                .accessibilityIdentifier("shortcuts.allowDelete")
                Toggle("shortcuts.allow_badge", isOn: Binding(
                    get: { model.draftPolicy.allowBadgeControl },
                    set: { model.draftPolicy.allowBadgeControl = $0 }
                ))
                .disabled(!model.backendAvailability.badges)
                .accessibilityIdentifier("shortcuts.allowBadge")
                if !model.backendAvailability.badges {
                    Text("shortcuts.allow_badge.unavailable")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Toggle("shortcuts.allow_refresh", isOn: Binding(
                    get: { model.draftPolicy.allowSpringBoardRefresh },
                    set: { model.draftPolicy.allowSpringBoardRefresh = $0 }
                ))
                .disabled(!model.backendAvailability.springBoardRefresh)
                .accessibilityIdentifier("shortcuts.allowRefresh")
                if !model.backendAvailability.springBoardRefresh {
                    Text("shortcuts.allow_refresh.unavailable")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("shortcuts.allowRefresh.unavailable")
                }
                LabeledContent(
                    "shortcuts.request_timeout",
                    value: "\(Int(model.draftPolicy.maxWaitInterval)) s"
                )

                if let applyError = model.applyError {
                    Text(applyError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                if model.didVerifyLastApply {
                    StatusBadge(
                        "shortcuts.policy_verified",
                        systemImage: "checkmark.seal.fill",
                        tone: .positive
                    )
                    .accessibilityIdentifier("shortcuts.policyVerified")
                }
                if model.hasModifiedDraft {
                    Button("common.revert", role: .destructive) {
                        model.discardDraft()
                    }
                    .accessibilityIdentifier("shortcuts.revert")
                }
            } header: {
                Text("shortcuts.section.permissions")
            } footer: {
                Text("shortcuts.permissions_footer")
            }
            .disabled(model.isApplying)

            Section("shortcuts.section.action_check") {
                Picker("shortcuts.action.select", selection: Binding(
                    get: { model.selectedFileAction },
                    set: { model.selectedFileAction = $0 }
                )) {
                    ForEach(ShortcutsFileAction.allCases) { action in
                        Text(NSLocalizedString(action.titleKey, comment: "")).tag(action)
                    }
                }
                TextField(
                    NSLocalizedString(model.selectedFileAction.primaryLabelKey, comment: ""),
                    text: Binding(
                        get: { model.actionPrimaryPath },
                        set: { model.actionPrimaryPath = $0 }
                    )
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                if model.selectedFileAction.showsSecondaryPath {
                    TextField("shortcuts.field.destination_folder", text: Binding(
                        get: { model.actionSecondaryPath },
                        set: { model.actionSecondaryPath = $0 }
                    ))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
                if model.selectedFileAction.showsName {
                    TextField("shortcuts.field.name", text: Binding(
                        get: { model.actionName },
                        set: { model.actionName = $0 }
                    ))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
                if model.selectedFileAction.showsReplace {
                    Toggle("shortcuts.replace_existing", isOn: Binding(
                        get: { model.replaceExisting },
                        set: { model.replaceExisting = $0 }
                    ))
                }
                Button {
                    if model.selectedFileAction.isDestructive {
                        showFileActionConfirmation = true
                    } else {
                        Task { await model.runSelectedFileAction() }
                    }
                } label: {
                    if model.isRunningAction {
                        ProgressView()
                    } else {
                        Label("shortcuts.action.run_selected", systemImage: "play.fill")
                    }
                }
                .disabled(model.isRunningAction)
                .accessibilityIdentifier("shortcuts.runReadCheck")

                if let actionError = model.actionError {
                    Text(actionError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("shortcuts.actionError")
                }
                if let actionMessage = model.actionMessage {
                    Text(actionMessage)
                        .font(.footnote)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("shortcuts.actionMessage")
                }
            }

            Section {
                if !model.isInboxAvailable {
                    Label("shortcuts.inbox.unavailable", systemImage: "tray.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("shortcuts.inboxUnavailable")
                }
                if model.isImportingAttachment {
                    Button("shortcuts.inbox.cancel_import", role: .cancel) {
                        model.cancelAttachmentImport()
                    }
                    .accessibilityIdentifier("shortcuts.cancelAttachmentImport")
                } else {
                    Button {
                        showAttachmentImporter = true
                    } label: {
                        Label("shortcuts.inbox.add", systemImage: "square.and.arrow.down")
                    }
                    .disabled(model.isRunningAction || model.isRefreshingInbox || !model.isInboxAvailable)
                    .accessibilityIdentifier("shortcuts.addAttachment")
                }

                if model.isRefreshingInbox {
                    ProgressView()
                } else {
                    Button {
                        Task { await model.refreshInbox() }
                    } label: {
                        Label("common.refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isRunningAction || !model.isInboxAvailable)
                    .accessibilityIdentifier("shortcuts.refreshInbox")
                }

                if model.entries.isEmpty {
                    Text("shortcuts.inbox.empty")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.entries) { entry in
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent(entry.name) {
                            Text(ByteFormatter.format(Int64(entry.byteCount)))
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent(NSLocalizedString(entry.kind.titleKey, comment: "")) {
                            Text(String(entry.sha256.prefix(12)))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("shortcuts.inbox.verify") {
                                Task { await model.verify(entry) }
                            }
                            .disabled(model.isRunningAction)
                            Button("shortcuts.inbox.remove", role: .destructive) {
                                entryPendingRemoval = entry
                            }
                            .disabled(model.isRunningAction || model.isRefreshingInbox)
                        }
                    }
                    .padding(.vertical, 4)
                }

                if let inboxError = model.inboxError {
                    Text(inboxError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("shortcuts.inboxError")
                }
                if let inboxMessage = model.inboxMessage {
                    Text(inboxMessage)
                        .font(.footnote)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("shortcuts.inboxMessage")
                }
            } header: {
                Text("shortcuts.section.inbox")
            } footer: {
                Text("shortcuts.inbox.footer")
            }

            Section("shortcuts.section.share_limits") {
                LabeledContent("Plist", value: "≤ 16 MB")
                LabeledContent("shortcuts.limit.wallpaper_pack", value: "≤ 256 MB")
                LabeledContent("shortcuts.limit.inspector_pack", value: "≤ 32 MB")
                LabeledContent("shortcuts.limit.theme", value: "≤ 64 KB")
                LabeledContent("shortcuts.kind.configMigration", value: "≤ 2 MB")
            }
        }
        .accessibilityIdentifier("module.detail.shortcutsShare")
        .navigationTitle("module.e4.shortcuts_share")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.hasModifiedDraft {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.apply") {
                        Task { await model.apply() }
                    }
                    .disabled(!model.canApply)
                    .accessibilityIdentifier("shortcuts.apply")
                }
            }
        }
        .task { await model.load() }
        .fileImporter(
            isPresented: $showAttachmentImporter,
            allowedContentTypes: [.propertyList, .zip, .json, .data]
        ) { result in
            switch result {
            case .success(let url):
                model.startAttachmentImport(from: url)
            case .failure(let error):
                model.noteInboxImportError(error)
            }
        }
        .confirmationDialog(
            "shortcuts.inbox.confirm_remove",
            isPresented: Binding(
                get: { entryPendingRemoval != nil },
                set: { if !$0 { entryPendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let entry = entryPendingRemoval {
                Button("shortcuts.inbox.remove", role: .destructive) {
                    entryPendingRemoval = nil
                    Task { await model.remove(entry) }
                }
            }
            Button("common.cancel", role: .cancel) {
                entryPendingRemoval = nil
            }
        } message: {
            if let entry = entryPendingRemoval {
                Text(entry.name)
            }
        }
        .confirmationDialog(
            "shortcuts.action.confirm_delete",
            isPresented: $showFileActionConfirmation,
            titleVisibility: .visible
        ) {
            Button("common.delete", role: .destructive) {
                Task { await model.runSelectedFileAction() }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text(model.actionPrimaryPath)
        }
    }
}
