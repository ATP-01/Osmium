import SwiftUI
import UIKit

public struct SettingsTabView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    private let container: AppContainer
    private let router: AppRouter

    @State private var preferences: SettingsPreferencesViewModel
    @State private var isScanning = false

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
        _preferences = State(
            initialValue: SettingsPreferencesViewModel(
                store: container.settingsPreferenceStore
            )
        )
    }

    private var appVersionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.3"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "5"
        return "\(short) (\(build))"
    }

    private var bundleIdentifierString: String {
        Bundle.main.bundleIdentifier ?? "atp01.osmium"
    }

    public var body: some View {
        List {
            Section {
                Picker("settings.appearance", selection: Binding(
                    get: { preferences.draft.appearance },
                    set: { preferences.draft.appearance = $0 }
                )) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.titleKey).tag(option)
                    }
                }
                .accessibilityIdentifier("settings.appearance")

                Picker("settings.files.default_sort", selection: Binding(
                    get: { preferences.draft.fileSort },
                    set: { preferences.draft.fileSort = $0 }
                )) {
                    Text("files.sort.name").tag(FileSortOption.name)
                    Text("files.sort.date").tag(FileSortOption.modifiedDate)
                    Text("files.sort.size").tag(FileSortOption.size)
                    Text("files.sort.kind").tag(FileSortOption.kind)
                }
                .accessibilityIdentifier("settings.files.defaultSort")

                Toggle("files.sort.folders_first", isOn: Binding(
                    get: { preferences.draft.foldersFirst },
                    set: { preferences.draft.foldersFirst = $0 }
                ))
                    .accessibilityIdentifier("settings.files.foldersFirst")

                Toggle("settings.files.confirm_delete", isOn: Binding(
                    get: { preferences.draft.confirmDelete },
                    set: { preferences.draft.confirmDelete = $0 }
                ))
                    .accessibilityIdentifier("settings.files.confirmDelete")

                if let applyError = preferences.applyError {
                    Text(applyError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("settings.preferences.error")
                }
                if preferences.didVerifyLastApply {
                    StatusBadge(
                        "settings.preferences.verified",
                        systemImage: "checkmark.seal.fill",
                        tone: .positive
                    )
                    .accessibilityIdentifier("settings.preferences.verified")
                }
                if preferences.hasModifiedDraft {
                    Button("common.revert", role: .destructive) {
                        preferences.discardDraft()
                    }
                    .accessibilityIdentifier("settings.preferences.revert")
                }

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    ModuleRow(
                        "settings.language",
                        systemImage: "globe",
                        tint: .blue
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.row.language")
            } header: {
                Text("settings.section.preferences")
            } footer: {
                Text("settings.footer.preferences")
            }
            .disabled(preferences.isApplying)

            Section("settings.section.transfer") {
                NavigationLink(value: AppRoute.module(.themeLibrary)) {
                    ModuleRow(
                        "module.e5.theme_library",
                        subtitle: "module.e5.theme_library.subtitle",
                        systemImage: "paintbrush.pointed.fill",
                        tint: .pink
                    )
                }
                .accessibilityIdentifier("module.row.themeLibrary")

                NavigationLink(value: AppRoute.module(.configTransfer)) {
                    ModuleRow(
                        "module.e6.config_transfer",
                        subtitle: "module.e6.config_transfer.subtitle",
                        systemImage: "arrow.left.arrow.right.square.fill",
                        tint: .teal
                    )
                }
                .accessibilityIdentifier("module.row.configTransfer")
            }

            Section("settings.section.system_extensions") {
                NavigationLink(value: AppRoute.module(.systemAccess)) {
                    ModuleRow(
                        "module.e2.system_access",
                        subtitle: "module.e2.system_access.subtitle",
                        systemImage: "lock.shield.fill",
                        tint: .green
                    )
                }
                .accessibilityIdentifier("module.row.systemAccess")

                NavigationLink(value: AppRoute.module(.pairingDiagnostics)) {
                    ModuleRow(
                        "module.e3.pairing_diagnostics",
                        subtitle: "module.e3.pairing_diagnostics.subtitle",
                        systemImage: "stethoscope",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("module.row.pairingDiagnostics")

                NavigationLink(value: AppRoute.module(.shortcutsShare)) {
                    ModuleRow(
                        "module.e4.shortcuts_share",
                        subtitle: "module.e4.shortcuts_share.subtitle",
                        systemImage: "square.and.arrow.up.fill",
                        tint: .purple
                    )
                }
                .accessibilityIdentifier("module.row.shortcutsShare")
            }

            Section("settings.section.advanced_diagnostics") {
                NavigationLink(value: AppRoute.taskCenter) {
                    ModuleRow(
                        "settings.advanced.task_log",
                        systemImage: "list.bullet.rectangle",
                        tint: .orange,
                        trailingText: "\(container.tasks.count)"
                    )
                }
                .accessibilityIdentifier("settings.row.taskCenter")

                NavigationLink(value: AppRoute.systemLog) {
                    ModuleRow(
                        "settings.log.title",
                        subtitle: "settings.log.subtitle",
                        systemImage: "doc.text.magnifyingglass",
                        tint: .gray
                    )
                }
                .accessibilityIdentifier("settings.row.systemLog")

                NavigationLink(value: AppRoute.versionLibrary(assetID: nil)) {
                    ModuleRow(
                        "settings.advanced.version_index",
                        systemImage: "clock.arrow.circlepath",
                        tint: .green,
                        trailingText: "\(container.versions.count)"
                    )
                }
                .accessibilityIdentifier("settings.row.versionLibrary")

                NavigationLink(value: AppRoute.writeValidationWorkspace) {
                    ModuleRow(
                        "write_validation.title",
                        systemImage: "checkmark.shield",
                        tint: .accentColor,
                        trailingText: "\(container.validationFiles.count)"
                    )
                }
                .accessibilityIdentifier("settings.row.writeValidation")

                Button {
                    Task {
                        isScanning = true
                        await container.runRecoveryScan()
                        isScanning = false
                    }
                } label: {
                    HStack {
                        ModuleRow(
                            "recovery.action.scan",
                            systemImage: "arrow.triangle.2.circlepath.circle",
                            tint: .accentColor
                        )
                        if isScanning {
                            ProgressView()
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isScanning)

                // The scan outcome belongs on the page where it was
                // tapped, not only on Home.
                ForEach(container.displayErrorMessages, id: \.self) { error in
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("settings.recoveryScanError")
                }
                if !container.blockedJournals.isEmpty {
                    Label(
                        String(
                            format: NSLocalizedString("settings.recovery.blocked_format", comment: ""),
                            container.blockedJournals.count
                        ),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("settings.recoveryBlocked")
                }
            }

            Section("settings.section.about") {
                LabeledContent("settings.version", value: appVersionString)
                LabeledContent("settings.bundle_id") {
                    Text(bundleIdentifierString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("home.app_group") {
                    Text(container.appGroupIdentifier)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("settings.license", value: "GPLv3")
            }
        }
        .listStyle(.insetGrouped)
        .tint(container.activeTheme?.accentColor(dark: colorScheme == .dark))
        .accessibilityIdentifier("settings.list")
        .navigationTitle("tab.settings")
        .toolbar {
            if preferences.hasModifiedDraft {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.apply") {
                        Task { await preferences.apply() }
                    }
                    .disabled(!preferences.canApply)
                    .accessibilityIdentifier("settings.preferences.apply")
                }
            }
        }
        .task { await preferences.reloadIfNeeded() }
    }
}
