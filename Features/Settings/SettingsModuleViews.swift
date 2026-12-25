import SwiftUI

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
    private let container: AppContainer

    @State private var documentsWritable: Bool?
    @State private var isChecking = false
    @State private var lastCheckDate: Date?
    @State private var backendNotice: String?

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        Form {
            Section("diagnostics.section.local_checks") {
                LabeledContent("diagnostics.check.documents") {
                    if let documentsWritable {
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
                    } else {
                        StatusBadge("recovery.status.clean", systemImage: "checkmark.shield.fill", tone: .positive)
                    }
                }

                if let lastCheckDate {
                    LabeledContent("diagnostics.last_checked") {
                        Text(lastCheckDate, format: .dateTime.hour().minute().second())
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    Task { await runLocalChecks() }
                } label: {
                    if isChecking {
                        ProgressView()
                    } else {
                        Label("diagnostics.action.run_local", systemImage: "play.circle")
                    }
                }
                .disabled(isChecking)
                .accessibilityIdentifier("diagnostics.runLocalButton")
            }

            Section {
                LabeledContent("diagnostics.pairing_status", value: NSLocalizedString("diagnostics.status.unpaired", comment: ""))
                LabeledContent("diagnostics.console_status", value: NSLocalizedString("diagnostics.status.stopped", comment: ""))

                Button {
                    backendNotice = NSLocalizedString("diagnostics.pairing_backend_required", comment: "")
                } label: {
                    Label("diagnostics.action.start_pairing", systemImage: "link.badge.plus")
                }
            } header: {
                Text("diagnostics.section.device_pairing")
            } footer: {
                Text("diagnostics.pairing_footer")
            }
        }
        .accessibilityIdentifier("module.detail.pairingDiagnostics")
        .navigationTitle("module.e3.pairing_diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .backendUnavailableAlert(message: $backendNotice)
        .task {
            await runLocalChecks()
        }
    }

    private func runLocalChecks() async {
        isChecking = true
        defer { isChecking = false }

        let fm = FileManager.default
        let docsURL = container.documentsRootURL
        documentsWritable = fm.isWritableFile(atPath: docsURL.path)
        await container.runRecoveryScan()
        lastCheckDate = Date()
    }
}

// MARK: - Shortcuts & Share

public struct ShortcutsShareModuleView: View {
    @Bindable private var draftStore: ModuleDraftStore

    public init(draftStore: ModuleDraftStore) {
        self.draftStore = draftStore
    }

    public var body: some View {
        Form {
            Section {
                DraftModeNoticeRow()
            }

            Section {
                Toggle("shortcuts.allow_read", isOn: $draftStore.drafts.shortcutsShare.allowShortcutRead)
                Toggle("shortcuts.allow_write", isOn: $draftStore.drafts.shortcutsShare.allowShortcutWrite)
                Toggle("shortcuts.allow_delete", isOn: $draftStore.drafts.shortcutsShare.allowShortcutDelete)
            } header: {
                Text("shortcuts.section.permissions")
            } footer: {
                Text("draft.footer.local_only")
            }

            Section("shortcuts.section.share_limits") {
                LabeledContent("Plist", value: "≤ 16 MB")
                LabeledContent("shortcuts.limit.wallpaper_pack", value: "≤ 256 MB")
                LabeledContent("shortcuts.limit.theme", value: "≤ 64 KB")
            }

            Section {
                Button("draft.action.reset", role: .destructive) {
                    draftStore.drafts.shortcutsShare = ShortcutsShareDraft()
                }
            }
        }
        .accessibilityIdentifier("module.detail.shortcutsShare")
        .navigationTitle("module.e4.shortcuts_share")
        .navigationBarTitleDisplayMode(.inline)
    }
}
