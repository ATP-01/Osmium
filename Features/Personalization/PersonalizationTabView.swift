import SwiftUI

public struct PersonalizationTabView: View {
    private let router: AppRouter

    public init(router: AppRouter) {
        self.router = router
    }

    public var body: some View {
        List {
            Section("personalization.section.cards") {
                NavigationLink(value: AppRoute.module(.wallet)) {
                    ModuleRow(
                        "module.d1.wallet",
                        subtitle: "module.d1.wallet.subtitle",
                        systemImage: "creditcard.fill",
                        tint: .purple
                    )
                }
                .accessibilityIdentifier("module.row.wallet")
            }

            Section("personalization.section.interface") {
                NavigationLink(value: AppRoute.module(.statusAppearance)) {
                    ModuleRow(
                        "module.d4.status_appearance",
                        subtitle: "module.d4.status_appearance.subtitle",
                        systemImage: "paintpalette.fill",
                        tint: .blue
                    )
                }
                .accessibilityIdentifier("module.row.statusAppearance")

                NavigationLink(value: AppRoute.module(.homeIcons)) {
                    ModuleRow(
                        "module.d5.home_icons",
                        subtitle: "module.d5.home_icons.subtitle",
                        systemImage: "square.grid.2x2.fill",
                        tint: .indigo
                    )
                }
                .accessibilityIdentifier("module.row.homeIcons")

                NavigationLink(value: AppRoute.module(.wallpapersCarPlay)) {
                    ModuleRow(
                        "module.d6.wallpapers_carplay",
                        subtitle: "module.d6.wallpapers_carplay.subtitle",
                        systemImage: "photo.on.rectangle.angled",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("module.row.wallpapersCarPlay")

                NavigationLink(value: AppRoute.module(.audioCapture)) {
                    ModuleRow(
                        "module.d7.audio_capture",
                        subtitle: "module.d7.audio_capture.subtitle",
                        systemImage: "speaker.wave.2.fill",
                        tint: .green
                    )
                }
                .accessibilityIdentifier("module.row.audioCapture")

                NavigationLink(value: AppRoute.module(.launchKeypads)) {
                    ModuleRow(
                        "module.d8.launch_keypads",
                        subtitle: "module.d8.launch_keypads.subtitle",
                        systemImage: "circle.grid.3x3.fill",
                        tint: .teal
                    )
                }
                .accessibilityIdentifier("module.row.launchKeypads")
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("personalization.list")
        .navigationTitle("tab.personalization")
    }
}
