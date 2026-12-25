import SwiftUI

/// viewer shell: header (size, source, lock, truncation), explicit Open As, the active
/// mode page, and the Apply/Discard chrome with a dirty-close guard.
public struct FileViewerView: View {
    private let container: AppContainer
    private let router: AppRouter

    @State private var model: FileViewerModel
    @State private var showClosePrompt = false
    @State private var pendingMode: EditorOpenMode?

    public init(
        location: EditorFileLocation,
        requestedMode: EditorOpenMode,
        container: AppContainer,
        router: AppRouter
    ) {
        self.container = container
        self.router = router
        self._model = State(
            initialValue: FileViewerModel(
                location: location,
                requestedMode: requestedMode,
                services: container.editorServices,
                resolver: EditorFileResolver(service: container.documentFileService)
            )
        )
    }

    public var body: some View {
        content
            .navigationTitle(model.fileName)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(model.handle.isDirty)
            .toolbar { toolbarContent }
            .task { await model.load() }
            .confirmationDialog(
                "editor.close.title",
                isPresented: $showClosePrompt,
                titleVisibility: .visible
            ) {
                Button(
                    pendingMode == nil ? "editor.close.discard" : "editor.close.discard_and_switch",
                    role: .destructive
                ) {
                    let switchTarget = pendingMode
                    pendingMode = nil
                    Task {
                        await model.handle.performDiscard()
                        if let switchTarget {
                            model.requestMode(switchTarget)
                        } else {
                            await model.close()
                            router.popCurrent()
                        }
                    }
                }
                Button("editor.close.keep_editing", role: .cancel) { pendingMode = nil }
            } message: {
                Text("editor.close.message")
            }
    }

    @ViewBuilder
    private var content: some View {
        if let resolveFailure = model.resolveFailure {
            List {
                Section("common.error") {
                    Text(resolveFailure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("files.editor.loadError")
                }
                Section("files.inspector.path") {
                    Text(model.displayPath)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            .listStyle(.insetGrouped)
        } else if let target = model.target {
            VStack(spacing: 0) {
                header
                modePage(target: target)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(model.sizeText)
                    .font(.caption.monospacedDigit())
                if model.isLocked {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityLabel(Text("editor.header.locked"))
                }
                if model.isTruncatedPreview {
                    StatusBadge("editor.header.truncated", systemImage: "scissors", tone: .warning)
                }
                Spacer()
                Text(NSLocalizedString(model.activeMode.titleKey, comment: ""))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Text(model.displayPath)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if !model.detectionSummary.isEmpty {
                Text(model.detectionSummary)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if let detectFailure = model.detectFailure {
                Text(detectFailure)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    @ViewBuilder
    private func modePage(target: EditorFileTarget) -> some View {
        switch model.activeMode {
        case .auto, .text:
            TextEditorPage(model: model.makeTextModel(), handle: model.handle)
        case .json:
            JSONEditorPage(model: model.makeJSONModel(), handle: model.handle)
        case .plist:
            PlistEditorPage(model: model.makePlistModel(), handle: model.handle)
        case .hex:
            HexEditorPage(model: model.makeHexModel(), handle: model.handle)
        case .sqlite:
            SQLiteEditorPage(model: model.makeSQLiteModel(), handle: model.handle)
        case .machO:
            MachOViewerPage(model: model.makeMachOModel())
        case .image:
            ImageViewerPage(url: target.url)
        case .media:
            MediaPlayerPage(url: target.url, services: model.services)
        case .quickLook:
            QuickLookPage(url: target.url)
        case .inspector:
            List {
                Section("editor.mode.inspector") {
                    NavigationLink {
                        FileMetadataPage(model: model.makeMetadataModel())
                    } label: {
                        ModuleRow("files.inspector.metadata", systemImage: "info.circle", tint: .secondary)
                    }
                    NavigationLink {
                        CustomInspectorPage(model: model.makeInspectorModel())
                    } label: {
                        ModuleRow("editor.inspector.title", systemImage: "curlybraces.square", tint: .accentColor)
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if model.handle.isDirty {
                Button("common.revert") {
                    Task { await model.handle.performDiscard() }
                }
                .disabled(model.handle.isApplying)
                .accessibilityIdentifier("files.editor.discardButton")

                Button {
                    Task { await model.handle.performApply() }
                } label: {
                    if model.handle.isApplying {
                        ProgressView()
                    } else {
                        Text("editor.action.apply").fontWeight(.semibold)
                    }
                }
                .disabled(!model.handle.canApply || model.handle.isApplying)
                .accessibilityIdentifier("files.editor.saveButton")
            }

            Menu {
                Button {
                    requestMode(.auto)
                } label: {
                    Label("editor.mode.auto", systemImage: EditorOpenMode.auto.systemImage)
                }
                Divider()
                ForEach(EditorOpenMode.manualChoices) { mode in
                    Button {
                        requestMode(mode)
                    } label: {
                        Label(LocalizedStringKey(mode.titleKey), systemImage: mode.systemImage)
                    }
                }
            } label: {
                Label("editor.action.open_as", systemImage: "ellipsis.circle")
            }
            .disabled(!model.canSwitchMode || model.handle.isApplying)
            .accessibilityIdentifier("files.editor.openAs")

            if model.handle.isDirty {
                Button("common.close") { requestClose() }
                    .accessibilityIdentifier("files.editor.closeButton")
            }
        }
    }

    /// A dirty page keeps its edits until the user chooses: the system back button is
    /// hidden, and the explicit Close action asks for discard or keep editing.
    private func requestClose() {
        guard model.handle.isDirty else {
            router.popCurrent()
            return
        }
        pendingMode = nil
        showClosePrompt = true
    }

    private func requestMode(_ mode: EditorOpenMode) {
        guard model.activeMode != mode else { return }
        if model.handle.isDirty {
            pendingMode = mode
            showClosePrompt = true
            return
        }
        model.requestMode(mode)
    }
}
