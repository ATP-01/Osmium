import SwiftUI

public struct FileTextEditorView: View {
    private let relativePath: String
    private let container: AppContainer
    private let router: AppRouter

    @State private var loadedItem: FileItem?
    @State private var originalText = ""
    @State private var draftText = ""
    @State private var snapshot: FileSnapshot = .absent
    @State private var versionCount = 0
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var lastSaveResult: FileSaveResult?
    @State private var errorMessage: String?

    public init(relativePath: String, container: AppContainer, router: AppRouter) {
        self.relativePath = relativePath
        self.container = container
        self.router = router
    }

    private var fileName: String {
        URL(fileURLWithPath: relativePath).lastPathComponent
    }

    private var hasUnsavedChanges: Bool {
        draftText != originalText
    }

    private var assetID: String {
        Asset.documentFile(relativePath: relativePath).id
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

            if let lastSaveResult, !hasUnsavedChanges {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text("files.editor.saved_verified")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(HashFormatter.short(lastSaveResult.sha256))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 40)
                }
            }

            Section {
                HStack {
                    Text("Documents/\(relativePath)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(ByteFormatter.format(Int64(draftText.utf8.count)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    TextEditor(text: $draftText)
                        .font(.body.monospaced())
                        .frame(minHeight: 260)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(isSaving)
                        .accessibilityIdentifier("files.editor.textView")
                }
            } header: {
                HStack {
                    Text("files.editor.content")
                    Spacer()
                    if hasUnsavedChanges {
                        Text("files.editor.unsaved")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if let sha = snapshot.sha256 {
                        Text(HashFormatter.short(sha))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("files.editor.details") {
                if let url = loadedItem?.url {
                    ShareLink(item: url) {
                        ModuleRow(
                            "files.action.share",
                            systemImage: "square.and.arrow.up",
                            tint: .blue
                        )
                    }
                }

                NavigationLink(value: AppRoute.versionLibrary(assetID: assetID)) {
                    ModuleRow(
                        "versions.title",
                        systemImage: "clock.arrow.circlepath",
                        tint: .green,
                        trailingText: "\(versionCount)"
                    )
                }

                NavigationLink(value: AppRoute.fileInspector(relativePath: relativePath)) {
                    ModuleRow(
                        "files.action.info",
                        systemImage: "info.circle",
                        tint: .secondary
                    )
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(fileName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if hasUnsavedChanges {
                    Button("common.revert") {
                        draftText = originalText
                    }
                    .disabled(isSaving)
                }

                Button {
                    Task { await save() }
                } label: {
                    if isSaving {
                        ProgressView()
                    } else {
                        Text("common.save")
                            .fontWeight(.semibold)
                    }
                }
                .disabled(!hasUnsavedChanges || isSaving || isLoading)
                .accessibilityIdentifier("files.editor.saveButton")
            }
        }
        .task(id: relativePath) {
            await load()
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loaded = try await container.documentFileService.readTextFile(relativePath: relativePath)
            loadedItem = loaded.item
            originalText = loaded.text
            draftText = loaded.text
            snapshot = loaded.snapshot
            versionCount = loaded.versions.count
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func save() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            let result = try await container.documentFileService.saveTextFile(
                relativePath: relativePath,
                content: draftText,
                expectedBaseHash: snapshot.sha256
            )
            lastSaveResult = result
            originalText = draftText
            loadedItem = result.item
            snapshot = FileSnapshot(existed: true, sha256: result.sha256, bytes: result.bytes)
            await container.refreshAll()
            let versions = (try? await container.versionStore.versions(for: assetID)) ?? []
            versionCount = versions.count
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
