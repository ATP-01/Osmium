import SwiftUI

public struct ToolboxTabView: View {
    private let container: AppContainer
    private let router: AppRouter

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
    }

    public var body: some View {
        List {
            Section("toolbox.section.apps_storage") {
                NavigationLink(value: AppRoute.module(.storageAnalysis)) {
                    ModuleRow(
                        "module.c4.storage_analysis",
                        subtitle: "module.c4.storage_analysis.subtitle",
                        systemImage: "chart.pie.fill",
                        tint: .indigo,
                        trailingText: container.storageUsage.map { ByteFormatter.format($0.documentsBytes) }
                    )
                }
                .accessibilityIdentifier("module.row.storageAnalysis")

                NavigationLink(value: AppRoute.module(.cleaner)) {
                    ModuleRow(
                        "module.c3.cleaner",
                        subtitle: "module.c3.cleaner.subtitle",
                        systemImage: "trash.fill",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("module.row.cleaner")

                NavigationLink(value: AppRoute.module(.appDirectory)) {
                    ModuleRow(
                        "module.c1.apps",
                        subtitle: "module.c1.apps.subtitle",
                        systemImage: "square.stack.3d.up.fill",
                        tint: .blue
                    )
                }
                .accessibilityIdentifier("module.row.appDirectory")

                NavigationLink(value: AppRoute.module(.dataBackup)) {
                    ModuleRow(
                        "module.c2.data_backup",
                        subtitle: "module.c2.data_backup.subtitle",
                        systemImage: "externaldrive.badge.timemachine",
                        tint: .green
                    )
                }
                .accessibilityIdentifier("module.row.dataBackup")
            }

            Section("toolbox.section.system") {
                NavigationLink(value: AppRoute.module(.mobileGestalt)) {
                    ModuleRow(
                        "module.d2.mobilegestalt",
                        subtitle: "module.d2.mobilegestalt.subtitle",
                        systemImage: "cpu.fill",
                        tint: .purple
                    )
                }
                .accessibilityIdentifier("module.row.mobileGestalt")

                NavigationLink(value: AppRoute.module(.systemTweaks)) {
                    ModuleRow(
                        "module.d3.system_tweaks",
                        subtitle: "module.d3.system_tweaks.subtitle",
                        systemImage: "slider.horizontal.3",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("module.row.systemTweaks")

                NavigationLink(value: AppRoute.module(.camera)) {
                    ModuleRow(
                        "module.d9.camera",
                        subtitle: "module.d9.camera.subtitle",
                        systemImage: "camera.fill",
                        tint: .teal
                    )
                }
                .accessibilityIdentifier("module.row.camera")
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("toolbox.list")
        .navigationTitle("tab.toolbox")
        .task {
            await container.refreshStorageUsage()
        }
    }
}
