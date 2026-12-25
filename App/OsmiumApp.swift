import SwiftUI

@main
public struct OsmiumApp: App {
    @State private var container = AppContainer.makeDefault(
        walletRootAccess: SystemWalletRootAccess(),
        systemAccess: LiveSystemTweakAccessProvider(),
        appearanceAuthorization: SystemAppearanceAuthorizationProvider(),
        appRootAccessProvider: SystemAppRootAccessProvider()
    )
    @State private var router = AppRouter()
    @AppStorage("osmium.appearance") private var appearanceRaw: String = AppAppearance.system.rawValue

    public init() {}

    private var appearance: AppAppearance {
        AppAppearance(rawValue: appearanceRaw) ?? .system
    }

    public var body: some Scene {
        WindowGroup {
            ThemedRootView(container: container, router: router)
                .preferredColorScheme(appearance.colorScheme)
        }
    }
}

/// Applies the active theme's accent color app-wide. Reads the container's
/// observable `activeTheme`, refreshed on bootstrap and on theme Apply.
private struct ThemedRootView: View {
    let container: AppContainer
    let router: AppRouter
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        RootView(container: container, router: router)
            .tint(container.activeTheme?.accentColor(dark: colorScheme == .dark))
    }
}
