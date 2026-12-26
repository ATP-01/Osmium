import SwiftUI

public struct FileTextEditorView: View {
    private let relativePath: String
    private let container: AppContainer
    private let router: AppRouter
    private let owningTab: AppTab

    public init(
        relativePath: String, container: AppContainer, router: AppRouter,
        owningTab: AppTab = .home
    ) {
        self.relativePath = relativePath
        self.container = container
        self.router = router
        self.owningTab = owningTab
    }

    public var body: some View {
        FileViewerView(
            location: .documents(relativePath: relativePath),
            requestedMode: .text,
            container: container,
            router: router,
            owningTab: owningTab,
            owningRoute: .fileEditor(relativePath: relativePath)
        )
    }
}
