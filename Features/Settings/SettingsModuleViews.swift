import SwiftUI

// MARK: - System Access

public struct SystemAccessModuleView: View {
    private let container: AppContainer
    @Bindable private var draftStore: ModuleDraftStore
    @State private var backendNotice: String?

    public init(container: AppContainer, draftStore: ModuleDraftStore) {
        self.container = container
        self.draftStore = draftStore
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

            Section("system_access.section.capabilities") {
                LabeledContent("system_access.cap.documents") {
                    StatusBadge("system_access.status.ready", systemImage: "checkmark.circle.fill", tone: .positive)
                }
                LabeledContent("system_access.cap.system_group") {
                    StatusBadge("system_access.status.pending", tone: .neutral)
                }
                LabeledContent("system_access.cap.wallet") {
                    StatusBadge("system_access.status.pending", tone: .neutral)
                }
                LabeledContent("system_access.cap.mobilegestalt") {
                    StatusBadge("system_access.status.pending", tone: .neutral)
                }
            }

            Section {
                Picker("system_access.backend_strategy", selection: $draftStore.drafts.systemAccess.backendStrategy) {
                    Text("system_access.strategy.auto").tag("auto")
                    Text("hotd0g").tag("hotd0g")
                    Text("Splork").tag("splork")
                    Text("worse_query").tag("worseQuery")
                }

                Button {
                    backendNotice = NSLocalizedString("system_access.probe_backend_required", comment: "")
                } label: {
                    Label("system_access.action.recheck", systemImage: "arrow.triangle.2.circlepath")
                }
            } header: {
                Text("system_access.section.routing")
            } footer: {
                Text("draft.footer.local_only")
            }
        }
        .accessibilityIdentifier("module.detail.systemAccess")
        .navigationTitle("module.e2.system_access")
        .navigationBarTitleDisplayMode(.inline)
        .backendUnavailableAlert(message: $backendNotice)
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
