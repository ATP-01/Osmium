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
            RootView(container: container, router: router)
                .preferredColorScheme(appearance.colorScheme)
        }
    }
}
