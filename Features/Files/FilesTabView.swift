import SwiftUI

/// Files tab root. Opening Files shows every location Osmium can reach —
/// its own Documents sandbox plus the privileged system directories —
/// instead of dropping the user into the sandbox alone.
public struct FilesTabView: View {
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
