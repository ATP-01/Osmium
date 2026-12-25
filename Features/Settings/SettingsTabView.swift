import SwiftUI
import UIKit

public struct SettingsTabView: View {
    @Environment(\.openURL) private var openURL
    private let container: AppContainer
    private let router: AppRouter

    @AppStorage("osmium.appearance") private var appearanceRaw: String = AppAppearance.system.rawValue
    @AppStorage("osmium.files.sortOption") private var defaultSortRaw: String = FileSortOption.name.rawValue
    @AppStorage("osmium.files.foldersFirst") private var foldersFirst: Bool = true
    @AppStorage("osmium.files.confirmDelete") private var confirmDelete: Bool = true

    @State private var isScanning = false

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
    }

    private var appearanceBinding: Binding<AppAppearance> {
        Binding(
            get: { AppAppearance(rawValue: appearanceRaw) ?? .system },
            set: { appearanceRaw = $0.rawValue }
        )
    }

    private var sortBinding: Binding<FileSortOption> {
        Binding(
            get: { FileSortOption(rawValue: defaultSortRaw) ?? .name },
            set: { defaultSortRaw = $0.rawValue }
        )
    }

    private var appVersionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private var bundleIdentifierString: String {
        Bundle.main.bundleIdentifier ?? "atp01.osmium"
    }

    public var body: some View {
        List {
            Section("settings.section.preferences") {
                Picker("settings.appearance", selection: appearanceBinding) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.titleKey).tag(option)
                    }
                }

                Picker("settings.files.default_sort", selection: sortBinding) {
                    Text("files.sort.name").tag(FileSortOption.name)
                    Text("files.sort.date").tag(FileSortOption.modifiedDate)
                    Text("files.sort.size").tag(FileSortOption.size)
                    Text("files.sort.kind").tag(FileSortOption.kind)
                }

                Toggle("files.sort.folders_first", isOn: $foldersFirst)
                Toggle("settings.files.confirm_delete", isOn: $confirmDelete)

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
        .accessibilityIdentifier("settings.list")
        .navigationTitle("tab.settings")
    }
}
