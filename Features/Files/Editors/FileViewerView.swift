import SwiftUI
import UIKit

/// viewer shell: header (size, source, lock, truncation), explicit Open As, the active
/// mode page, and the Apply/Discard chrome with a dirty-close guard.
public struct FileViewerView: View {
    private let container: AppContainer
    private let router: AppRouter

    @State private var model: FileViewerModel
    @State private var showClosePrompt = false
    @State private var pendingMode: EditorOpenMode?
    @State private var showShareSheet = false
    @State private var shareURL: URL?
    @State private var didCopy = false
    @State private var copyError: String?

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
            .sheet(isPresented: $showShareSheet) {
                if let shareURL {
                    ActivityShareSheet(items: [shareURL])
                }
            }
            .alert(
                "common.error",
                isPresented: Binding(
                    get: { copyError != nil },
                    set: { if !$0 { copyError = nil } }
                )
            ) {
                Button("common.done", role: .cancel) { copyError = nil }
            } message: {
                Text(copyError ?? "")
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
                modeMenu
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
            if target.isInsideDocuments {
                QuickLookPage(url: target.url)
            } else {
                // QuickLook runs in another process that cannot read a
                // privileged path; hand it a staged sandbox copy instead.
                StagedQuickLookPage(target: target)
            }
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
                    copyContent()
                } label: {
                    Label(
                        LocalizedStringKey(
                            model.handle.isDirty
                                ? "editor.action.copy_content_dirty"
                                : "editor.action.copy_content"
                        ),
                        systemImage: "doc.on.doc"
                    )
                }
                .disabled(model.handle.isDirty)
                .accessibilityIdentifier("files.editor.copyContent")

                Button {
                    copyPath()
                } label: {
                    Label("editor.action.copy_path", systemImage: "link")
                }
                .accessibilityIdentifier("files.editor.copyPath")
            } label: {
                Label(
                    LocalizedStringKey(didCopy ? "editor.action.copied" : "files.action.copy"),
                    systemImage: didCopy ? "checkmark" : "doc.on.doc"
                )
            }
            .disabled(model.target == nil)
            .accessibilityIdentifier("files.editor.copy")

            Button {
                prepareShare()
            } label: {
                Label("files.action.share", systemImage: "square.and.arrow.up")
            }
            .disabled(model.target == nil || model.handle.isDirty)
            .accessibilityIdentifier("files.editor.share")

            if model.handle.isDirty {
                Button("common.close") { requestClose() }
                    .accessibilityIdentifier("files.editor.closeButton")
            }
        }
    }

    /// Viewer-mode switching lives in the header now; the top-right
    /// toolbar is copy and share.
    private var modeMenu: some View {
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
            HStack(spacing: 3) {
                Text(NSLocalizedString(model.activeMode.titleKey, comment: ""))
                    .font(.caption.weight(.medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.secondary)
        }
        .disabled(!model.canSwitchMode || model.handle.isApplying)
        .accessibilityIdentifier("files.editor.openAs")
        .accessibilityLabel(Text("editor.action.open_as"))
    }

    /// Copies the file's text when it really is decodable text within a
    /// sane size; anything else reports why instead of putting binary
    /// garbage on the pasteboard. Copy Path is always available.
    private func copyContent() {
        guard let target = model.target else { return }
        // The draft is not on disk yet; copying would silently put the stale
        // saved content on the pasteboard.
        guard !model.handle.isDirty else {
            copyError = NSLocalizedString("editor.action.copy_content_dirty", comment: "")
            return
        }
        do {
            // Check the size before loading: a huge privileged file must
            // not be pulled into memory just to be refused.
            let attributes = try FileManager.default.attributesOfItem(
                atPath: target.url.path
            )
            let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? Int64.max
            guard fileSize <= 2_000_000 else {
                copyError = NSLocalizedString("editor.action.copy_content_failed", comment: "")
                return
            }
            let data = try Data(contentsOf: target.url)
            guard data.count <= 2_000_000,
                  let text = String(data: data, encoding: .utf8)
            else {
                copyError = NSLocalizedString("editor.action.copy_content_failed", comment: "")
                return
            }
            UIPasteboard.general.string = text
            markCopied()
        } catch {
            copyError = error.localizedDescription
        }
    }

    /// Share targets run in other processes: a privileged URL would be
    /// unreadable there (and a dirty draft is not on disk at all), so
    /// stage a sandbox copy first. Documents files share directly.
    private func prepareShare() {
        guard let target = model.target, !model.handle.isDirty else { return }
        if target.isInsideDocuments {
            shareURL = target.url
            showShareSheet = true
            return
        }
        do {
            shareURL = try Self.stageCopy(of: target.url)
            showShareSheet = true
        } catch {
            copyError = error.localizedDescription
        }
    }

    static func stageCopy(of url: URL) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let staged = directory.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: staged)
        return staged
    }

    private func copyPath() {
        guard let target = model.target else { return }
        UIPasteboard.general.string = target.url.path
        markCopied()
    }

    private func markCopied() {
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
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

/// QuickLook over a staged sandbox copy of a privileged file.
private struct StagedQuickLookPage: View {
    let target: EditorFileTarget
    @State private var stagedURL: URL?
    @State private var failure: String?

    var body: some View {
        Group {
            if let stagedURL {
                QuickLookPage(url: stagedURL)
            } else if let failure {
                Text(failure)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .padding()
            } else {
                ProgressView()
            }
        }
        .task(id: target.url) {
            do {
                stagedURL = try FileViewerView.stageCopy(of: target.url)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
