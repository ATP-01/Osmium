import SwiftUI

/// Home tab (0.3.3): only the access-detection banner
/// box on top, then the entire former Files tab content below it. The
/// Files tab is gone; device/storage/quick-actions/recent-files home
/// sections were deleted. Task Center remains reachable from Settings.
public struct HomeView: View {
    private let container: AppContainer
    private let router: AppRouter

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
    }

    public var body: some View {
        FileLocationsView(container: container, router: router)
    }
}
