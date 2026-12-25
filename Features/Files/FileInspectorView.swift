import SwiftUI

public struct FileInspectorView: View {
    private let relativePath: String
    private let container: AppContainer
    private let router: AppRouter

    @State private var item: FileItem?
    @State private var sha256: String?
    @State private var isLoading = false
    @State private var errorMessage: String?

    public init(relativePath: String, container: AppContainer, router: AppRouter) {
        self.relativePath = relativePath
        self.container = container
        self.router = router
    }

    private var displayName: String {
        URL(fileURLWithPath: relativePath).lastPathComponent
    }

    public var body: some View {
        List {
            if let errorMessage {
                Section("common.error") {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            if isLoading {
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            } else if let item {
                Section("files.inspector.metadata") {
                    LabeledContent("files.inspector.name", value: item.name)
                    LabeledContent("files.inspector.path") {
                        Text("Documents/\(item.relativePath)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                    LabeledContent("files.inspector.kind", value: item.isDirectory
                        ? NSLocalizedString("files.kind.folder", comment: "")
                        : (item.fileExtension.isEmpty ? NSLocalizedString("files.kind.file", comment: "") : item.fileExtension.uppercased())
                    )
                    if item.isDirectory {
                        LabeledContent("files.inspector.items", value: "\(item.childCount ?? 0)")
                    } else {
                        LabeledContent("files.inspector.size", value: ByteFormatter.format(item.size))
                    }
                    LabeledContent("files.inspector.modified") {
                        Text(item.modifiedAt, format: .dateTime)
                            .foregroundStyle(.secondary)
                    }
                    if let createdAt = item.createdAt {
                        LabeledContent("files.inspector.created") {
                            Text(createdAt, format: .dateTime)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let sha256 {
                        LabeledContent("diff.sha256") {
                            Text(HashFormatter.short(sha256))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("files.inspector.actions") {
                    if !item.isDirectory {
                        NavigationLink(
                            value: AppRoute.fileViewer(
                                location: .documents(relativePath: item.relativePath),
                                mode: .auto
                            )
                        ) {
                            ModuleRow(
                                "editor.action.open_viewer",
                                systemImage: "doc.text.magnifyingglass",
                                tint: .accentColor
                            )
                        }

                        Menu {
                            ForEach(EditorOpenMode.manualChoices) { mode in
                                Button {
                                    router.push(
                                        .fileViewer(
                                            location: .documents(relativePath: item.relativePath),
                                            mode: mode
                                        ),
                                        in: .files
                                    )
                                } label: {
                                    Label(LocalizedStringKey(mode.titleKey), systemImage: mode.systemImage)
                                }
                            }
                        } label: {
                            ModuleRow(
                                "editor.action.open_as",
                                systemImage: "ellipsis.circle",
                                tint: .secondary
                            )
                        }

                        NavigationLink(value: AppRoute.fileEditor(relativePath: item.relativePath)) {
                            ModuleRow(
                                "files.action.open_as_text",
                                systemImage: "doc.text",
                                tint: .secondary
                            )
                        }
                    }

                    ShareLink(item: item.url) {
                        ModuleRow(
                            "files.action.share",
                            systemImage: "square.and.arrow.up",
                            tint: .blue
                        )
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: relativePath) {
            await load()
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let info = try await container.documentFileService.itemInfo(relativePath: relativePath)
            item = info.item
            sha256 = info.sha256
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
