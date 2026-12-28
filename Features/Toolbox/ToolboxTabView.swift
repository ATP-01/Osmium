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
                NavigationLink(value: AppRoute.module(.cleaner)) {
                    ModuleRow(
                        "module.c3.cleaner",
                        systemImage: "trash.fill",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("module.row.cleaner")

            }

            Section("toolbox.section.system") {
                NavigationLink(value: AppRoute.module(.mobileGestalt)) {
                    ModuleRow(
                        "module.d2.mobilegestalt",
                        systemImage: "cpu.fill",
                        tint: .purple
                    )
                }
                .accessibilityIdentifier("module.row.mobileGestalt")

                NavigationLink(value: AppRoute.module(.systemTweaks)) {
                    ModuleRow(
                        "module.d3.system_tweaks",
                        systemImage: "slider.horizontal.3",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("module.row.systemTweaks")

                NavigationLink(value: AppRoute.module(.camera)) {
                    ModuleRow(
                        "module.d9.camera",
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
    }
}
