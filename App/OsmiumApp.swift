import SwiftUI

@main
public struct OsmiumApp: App {
    @State private var container: AppContainer
    @State private var router = AppRouter()
    @AppStorage("osmium.appearance") private var appearanceRaw: String = AppAppearance.system.rawValue

    public init() {
        // Orphaned file-browser preferences (dropped in 0.3.10):
        // remove the stored values instead of leaving dead keys
        // in defaults forever. Idempotent; absent keys no-op.
        for key in [
            "osmium.files.sortOption",
            "osmium.files.foldersFirst",
            "osmium.files.confirmDelete",
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        // Segment the cumulative bridge log by session before any
        // probe writes into it.
        SystemLogFile.appendSessionHeaderOnce()
        _container = State(initialValue: Self.makeContainer())
    }

    /// Built outside the stored-property initializer: passing four freshly
    /// constructed providers straight into `makeDefault`'s optional
    /// existential parameters there crashes the Swift 6.1.2 frontend in
    /// SILGen (existential erasure inside stored-property initialization).
    /// Pre-erasing each provider into an explicitly typed local keeps the
    /// call itself trivial. Behavior is unchanged.
    @MainActor
    private static func makeContainer() -> AppContainer {
        let walletRootAccess: (any WalletPassesRootAccess)? = SystemWalletRootAccess()
        let systemAccess: (any SystemTweakAccessProvider)? = LiveSystemTweakAccessProvider()
        let appearanceAuthorization: (any AppearanceAuthorizationProvider)? =
            SystemAppearanceAuthorizationProvider()
        let appRootAccessProvider: (any AppRootAccessProvider)? = SystemAppRootAccessProvider()
        let mediaRootProvider: (any MediaRootProviding)? = SystemMediaRootProvider()
        return AppContainer.makeDefault(
            walletRootAccess: walletRootAccess,
            systemAccess: systemAccess,
            appearanceAuthorization: appearanceAuthorization,
            appRootAccessProvider: appRootAccessProvider,
            mediaRootProvider: mediaRootProvider
        )
    }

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
