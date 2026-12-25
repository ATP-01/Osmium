import SwiftUI

public struct FileTextEditorView: View {
    private let relativePath: String
    private let container: AppContainer
    private let router: AppRouter

    public init(relativePath: String, container: AppContainer, router: AppRouter) {
        self.relativePath = relativePath
        self.container = container
        self.router = router
    }

    public var body: some View {
        FileViewerView(
            location: .documents(relativePath: relativePath),
            requestedMode: .text,
            container: container,
            router: router
        )
    }
}
