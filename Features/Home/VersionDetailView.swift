import SwiftUI

public struct VersionDetailView: View {
    private let versionID: UUID
    private let container: AppContainer

    @State private var previewText: String?
    @State private var currentSnapshot: FileSnapshot?
    @State private var isLoadingContent = false
    @State private var showRestoreConfirmation = false
    @State private var isRestoring = false
    @State private var restoreReceipt: WriteReceipt?
    @State private var errorMessage: String?

    public init(versionID: UUID, container: AppContainer) {
        self.versionID = versionID
        self.container = container
    }

    private var version: VersionRecord? {
        container.versions.first { $0.id == versionID }
    }

    private func isDocumentAsset(_ version: VersionRecord) -> Bool {
        version.assetID.hasPrefix("documents:")
    }

    /// Privileged editor files (outside Documents) record versions under an
    /// `editor-file:` asset. Neither restore route can write those back: the
    /// document route is confined to Documents and the validation route would
    /// target a same-named validation file. Restore stays honestly disabled
    /// for them instead of silently restoring the wrong file.
    private func isEditorFileAsset(_ version: VersionRecord) -> Bool {
        version.assetID.hasPrefix("editor-file:")
    }

    public var body: some View {
        Group {
            if let version {
                List {
                    Section("version.detail.metadata") {
                        LabeledContent("task.detail.target", value: version.relativePath)
                        LabeledContent("version.detail.direction") {
                            StatusBadge.forVersionDirection(version.direction)
                        }
                        LabeledContent("version.detail.created") {
                            Text(version.createdAt, format: .dateTime)
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("version.detail.state") {
                            Text(version.existed ? ByteFormatter.format(version.bytes) : NSLocalizedString("common.absent", comment: ""))
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("diff.sha256") {
                            Text(HashFormatter.short(version.contentDigest))
                                .font(.subheadline.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        LabeledContent("version.detail.manifest_sha") {
                            Text(HashFormatter.short(version.manifestHash))
                                .font(.subheadline.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    if version.existed {
                        Section("version.detail.content") {
                            if isLoadingContent {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else if let previewText {
                                ScrollView([.vertical, .horizontal]) {
                                    Text(previewText.isEmpty ? " " : previewText)
                                        .font(.caption.monospaced())
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(minHeight: 80, maxHeight: 260)
                            }
                        }
                    }

                    if let restoreReceipt {
                        Section {
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("version.restore.verified")
                                        .font(.subheadline.weight(.medium))
                                    Text(HashFormatter.short(restoreReceipt.verifiedHash))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    if let errorMessage {
                        Section("common.error") {
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }

                    Section {
                        Button {
                            Task { await prepareRestoreConfirmation(for: version) }
                        } label: {
                            if isRestoring {
                                ProgressView()
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            } else {
                                Label("version.action.restore", systemImage: "arrow.uturn.backward.circle.fill")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                        }
                        .disabled(isRestoring || isLoadingContent || isEditorFileAsset(version))
                    } footer: {
                        if isEditorFileAsset(version) {
                            Text("version.restore.editor_file_unavailable")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable {
                    await loadVersionAndSnapshot()
                }
                .confirmationDialog(
                    "version.restore.confirm_title",
                    isPresented: $showRestoreConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("version.action.restore") {
                        Task { await performRestore(version: version) }
                    }
                    Button("common.cancel", role: .cancel) {}
                } message: {
                    Text(
                        version.existed
                            ? LocalizedStringKey("version.restore.confirm_message")
                            : LocalizedStringKey("version.restore.confirm_absent_message")
                    )
                }
            } else {
                ContentUnavailableView("version.detail.not_found", systemImage: "clock.badge.questionmark")
            }
        }
        .navigationTitle("version.detail.title")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: versionID) {
            await loadVersionAndSnapshot()
        }
    }

    private func fetchCurrentSnapshot(for version: VersionRecord) async throws -> FileSnapshot {
        if isDocumentAsset(version) {
            return try await container.documentFileService.currentSnapshot(relativePath: version.relativePath)
        } else {
            return try await container.writeValidationUseCase.currentSnapshot(relativePath: version.relativePath)
        }
    }

    private func loadVersionAndSnapshot() async {
        guard let version else {
            previewText = nil
            currentSnapshot = nil
            return
        }
        isLoadingContent = true
        errorMessage = nil
        defer { isLoadingContent = false }
        do {
            // No snapshot route exists for editor-file assets; fetching one
            // would read an unrelated validation file with the same name.
            currentSnapshot = isEditorFileAsset(version)
                ? nil
                : try await fetchCurrentSnapshot(for: version)
            if version.existed {
                if let data = try await container.writeValidationUseCase.versionContent(versionID: version.id) {
                    previewText = String(data: data, encoding: .utf8) ?? "<binary \(data.count) bytes>"
                }
            } else {
                previewText = nil
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func prepareRestoreConfirmation(for version: VersionRecord) async {
        errorMessage = nil
        guard !isEditorFileAsset(version) else {
            errorMessage = NSLocalizedString("version.restore.editor_file_unavailable", comment: "")
            return
        }
        if currentSnapshot == nil {
            do {
                currentSnapshot = try await fetchCurrentSnapshot(for: version)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        showRestoreConfirmation = true
    }

    private func performRestore(version: VersionRecord) async {
        guard !isEditorFileAsset(version) else {
            errorMessage = NSLocalizedString("version.restore.editor_file_unavailable", comment: "")
            return
        }
        isRestoring = true
        errorMessage = nil
        restoreReceipt = nil
        defer { isRestoring = false }

        do {
            let baseline: FileSnapshot
            if let observed = currentSnapshot {
                baseline = observed
            } else {
                baseline = try await fetchCurrentSnapshot(for: version)
            }

            let receipt: WriteReceipt
            if isDocumentAsset(version) {
                receipt = try await container.documentFileService.restoreVersion(
                    versionID: version.id,
                    relativePath: version.relativePath,
                    expectedBaseExisted: baseline.existed,
                    expectedBaseHash: baseline.sha256
                )
            } else {
                let plan = RestorePlan(
                    asset: Asset.validationFile(relativePath: version.relativePath),
                    relativePath: version.relativePath,
                    targetVersionID: version.id,
                    expectedBaseExisted: baseline.existed,
                    expectedBaseHash: baseline.sha256
                )
                receipt = try await container.writeValidationUseCase.restoreVersion(plan: plan)
            }

            restoreReceipt = receipt
            currentSnapshot = FileSnapshot(
                existed: receipt.verifiedExisted,
                sha256: receipt.verifiedHash,
                bytes: receipt.verifiedBytes
            )
            await container.refreshAll()
        } catch {
            errorMessage = error.localizedDescription
            await container.refreshAll()
        }
    }
}
