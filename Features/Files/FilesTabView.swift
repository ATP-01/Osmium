import SwiftUI

public struct FilesTabView: View {
    private let container: AppContainer
    private let router: AppRouter

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
    }

    public var body: some View {
        FileBrowserView(
            directoryRelativePath: "",
            container: container,
            router: router
        )
    }
}
