import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - System Access

public struct SystemAccessModuleView: View {
    private let container: AppContainer
    @State private var model: SystemAccessViewModel

    public init(container: AppContainer) {
        self.container = container
        _model = State(initialValue: SystemAccessViewModel(
            routes: .shared,
            hasActiveTasks: { [weak container] in (container?.activeTaskCount ?? 0) > 0 }
        ))
    }

    private var routeSelection: Binding<String> {
        Binding(
            get: { model.draftRoute.rawValue },
            set: { value in
                if let route = AccessRoute(rawValue: value), route.isSystemRoute {
                    model.draftRoute = route
                }
            }
        )
    }

    public var body: some View {
        Form {
            Section("system_access.section.identity") {
                LabeledContent("settings.bundle_id") {
                    Text(Bundle.main.bundleIdentifier ?? "atp01.osmium")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("home.app_group") {
                    Text(container.appGroupIdentifier)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("home.system", value: container.systemVersionDescription)
            }

            Section("system_access.section.routing") {
                Picker("system_access.backend_strategy", selection: routeSelection) {
                    Text("system_access.strategy.auto").tag(AccessRoute.auto.rawValue)
                    Text("hotd0g").tag(AccessRoute.hotd0g.rawValue)
                    Text("worse_query").tag(AccessRoute.worseQuery.rawValue)
                    Text("container_manager").tag(AccessRoute.containerManager.rawValue)
                }
                .accessibilityIdentifier("systemAccess.routePicker")

                LabeledContent("system_access.active_route", value: model.appliedRoute.displayName)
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
                LabeledContent("container_manager", value: statusText("containerManagerEntitled"))
                LabeledContent("system_access.signed_groups", value: model.status["worseQueryGroups"] ?? "—")
                LabeledContent("system_access.mg_race", value: statusText("mobileGestaltNeedsRace"))
                Button {
                    model.refreshStatus()
                } label: {
                    Label("system_access.action.refresh_status", systemImage: "arrow.clockwise")
                }
            }

            Section("system_access.section.probes") {
                ForEach(SystemAccessProbeTarget.allCases) { target in
                    probeSection(target)
                }
            }
        }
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

    @ViewBuilder
    private func probeSection(_ target: SystemAccessProbeTarget) -> some View {
        let result = model.results[target]
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(probeTitle(target))
                Spacer()
                if let result {
                    StatusBadge(
                        result.succeeded ? "system_access.status.available" : "system_access.status.failed",
                        systemImage: result.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill",
                        tone: result.succeeded ? .positive : .critical
                    )
                } else {
                    StatusBadge("system_access.status.unchecked", tone: .neutral)
                }
            }

            if let result {
                if let route = result.route {
                    LabeledContent("system_access.actual_route", value: route.displayName)
                }
                if result.succeeded {
                    LabeledContent("system_access.entry_count", value: "\(result.entryCount)")
                } else if let error = result.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                Text(result.date, format: .dateTime.hour().minute().second())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await model.probe(target) }
            } label: {
                HStack {
                    Label("system_access.action.probe", systemImage: "arrow.triangle.2.circlepath")
                    if model.activeProbe == target {
                        ProgressView()
                    }
                }
            }
            .disabled(model.isProbing)
            .accessibilityIdentifier(target == .systemGroup ? "systemAccess.probeSystemGroup" : "systemAccess.probeWallet")
        }
    }

    private func probeTitle(_ target: SystemAccessProbeTarget) -> LocalizedStringKey {
        switch target {
        case .systemGroup: "system_access.cap.system_group"
        case .wallet: "system_access.cap.wallet"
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

public struct PairingDiagnosticsModuleView: View {
    @Environment(\.openURL) private var openURL
    private let container: AppContainer

    @State private var model: PairingDiagnosticsViewModel
    @State private var connectivityModel: ConnectivityDiagnosticsViewModel
    @State private var showClassicImporter = false
    @State private var showForgetConfirmation = false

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
                    if container.blockedJournals.isEmpty {
                        StatusBadge("recovery.status.clean", systemImage: "checkmark.shield.fill", tone: .positive)
                    } else {
                        StatusBadge("recovery.status.blocked", systemImage: "exclamationmark.triangle.fill", tone: .critical)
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

            Section {
                LabeledContent("diagnostics.console_status") {
                    StatusBadge(
                        model.backendAvailable ? "system_access.status.ready" : "diagnostics.status.unavailable",
                        systemImage: model.backendAvailable ? "checkmark.circle.fill" : "xmark.circle.fill",
                        tone: model.backendAvailable ? .positive : .critical
                    )
                }
                pairingStateRows

                if let sessionMessage = model.sessionMessage {
                    Text(sessionMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let actionError = model.actionError, actionError != model.sessionMessage {
                    Text(actionError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("diagnostics.pairingError")
                }
                if let actionMessage = model.actionMessage {
                    Text(actionMessage)
                        .font(.footnote)
                        .foregroundStyle(.green)
                }

                if model.isPairingActive {
                    Button("diagnostics.action.cancel_pairing", role: .destructive) {
                        Task { await model.cancelPairing() }
                    }
                    .disabled(model.isPairingActionRunning)
                    .accessibilityIdentifier("diagnostics.cancelPairing")
                } else {
                    Button {
                        Task { await model.beginPairing() }
                    } label: {
                        Label("diagnostics.action.start_pairing", systemImage: "link.badge.plus")
                    }
                    .disabled(model.isPairingActionRunning || !model.backendAvailable)
                    .accessibilityIdentifier("diagnostics.startPairing")
                }

                Button {
                    showClassicImporter = true
                } label: {
                    Label("diagnostics.action.import_classic", systemImage: "doc.badge.plus")
                }
                .disabled(model.isPairingActionRunning || model.isPairingActive)
                .accessibilityIdentifier("diagnostics.importClassic")

                if model.hasClassicPairing {
                    Button("diagnostics.action.remove_classic", role: .destructive) {
                        Task { await model.removeClassicPairing() }
                    }
                    .disabled(model.isPairingActionRunning || model.isPairingActive)
                }

                if model.record != nil || model.hasClassicPairing {
                    Button("diagnostics.action.forget_pairing", role: .destructive) {
                        showForgetConfirmation = true
                    }
                    .disabled(model.isPairingActionRunning || model.isPairingActive)
                }

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    Label("diagnostics.action.open_settings", systemImage: "gear")
                }
                .accessibilityIdentifier("diagnostics.openSettings")
            } header: {
                Text("diagnostics.section.device_pairing")
            } footer: {
                Text("diagnostics.pairing_footer")
            }

            ConnectivityConsoleSection(model: connectivityModel)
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
            await model.runLocalChecks()
        }
        .task {
            while !Task.isCancelled {
                await model.refresh()
                await connectivityModel.refreshConsole()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .fileImporter(
            isPresented: $showClassicImporter,
            allowedContentTypes: [.propertyList]
        ) { result in
            switch result {
            case .success(let url):
                Task { await model.importClassicPairing(from: url) }
            case .failure(let error):
                model.actionError = error.localizedDescription
            }
        }
        .confirmationDialog(
            "diagnostics.confirm_forget",
            isPresented: $showForgetConfirmation,
            titleVisibility: .visible
        ) {
            Button("diagnostics.action.forget_pairing", role: .destructive) {
                Task { await model.forgetPairing() }
            }
            Button("common.cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var pairingStateRows: some View {
        switch model.state {
        case .idle:
            LabeledContent("diagnostics.pairing_status", value: NSLocalizedString("diagnostics.status.unpaired", comment: ""))
        case .advertising(let serviceID, let port):
            LabeledContent("diagnostics.pairing_status") {
                StatusBadge("diagnostics.status.advertising", systemImage: "dot.radiowaves.left.and.right", tone: .accent)
            }
            if let serviceID {
                LabeledContent("Bonjour", value: serviceID)
            }
            if let port {
                LabeledContent("TCP", value: "\(port)")
            }
        case .pairing(let pin):
            LabeledContent("diagnostics.pairing_status", value: NSLocalizedString("diagnostics.status.confirm_pin", comment: ""))
            Text(pin)
                .font(.title.monospacedDigit().weight(.semibold))
                .textSelection(.enabled)
                .accessibilityIdentifier("diagnostics.pairingPIN")
            Button {
                UIPasteboard.general.string = pin
                model.notePINCopied()
            } label: {
                Label("diagnostics.action.copy_pin", systemImage: "doc.on.doc")
            }
            .accessibilityIdentifier("diagnostics.copyPIN")
        case .paired(let record):
            LabeledContent("diagnostics.pairing_status") {
                StatusBadge("diagnostics.status.paired", systemImage: "checkmark.seal.fill", tone: .positive)
            }
            if let record {
                LabeledContent("diagnostics.device_name", value: record.deviceName)
                LabeledContent("home.device", value: record.deviceModel)
            } else {
                Text("diagnostics.classic_ready")
                    .foregroundStyle(.secondary)
            }
        case .failed:
            LabeledContent("diagnostics.pairing_status") {
                StatusBadge("diagnostics.status.failed", systemImage: "xmark.circle.fill", tone: .critical)
            }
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
