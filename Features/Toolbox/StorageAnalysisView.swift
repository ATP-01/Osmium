import SwiftUI

public struct StorageAnalysisView: View {
    private let container: AppContainer
    private let router: AppRouter

    @State private var breakdown: WorkspaceStorageBreakdown?
    @State private var isLoading = false
    @State private var errorMessage: String?

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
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

            if let usage = container.storageUsage {
                Section("storage.section.device_volume") {
                    if usage.totalBytes > 0 {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("storage.used")
                                Spacer()
                                Text("\(ByteFormatter.format(usage.usedBytes)) / \(ByteFormatter.format(usage.totalBytes))")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: usage.usedFraction)
                                .tint(usage.usedFraction > 0.9 ? .red : .accentColor)
                        }
                        .padding(.vertical, 4)
                    }

                    LabeledContent("home.available_space", value: ByteFormatter.format(usage.availableBytes))
                    LabeledContent("storage.documents_count", value: "\(usage.documentsFileCount)")
                    LabeledContent("storage.folders_count", value: "\(usage.documentsFolderCount)")
                }
            }

            if let breakdown {
                Section("storage.section.osmium_breakdown") {
                    LabeledContent("storage.category.documents", value: ByteFormatter.format(breakdown.documentsBytes))
                    LabeledContent("storage.category.backups", value: ByteFormatter.format(breakdown.backupsBytes))
                    LabeledContent("storage.category.metadata", value: ByteFormatter.format(breakdown.metadataBytes))
                    LabeledContent("storage.category.temporary", value: ByteFormatter.format(breakdown.temporaryBytes))
                    LabeledContent("storage.category.total_managed", value: ByteFormatter.format(breakdown.totalManagedBytes))
                }

                Section("storage.section.largest_files") {
                    if breakdown.largestFiles.isEmpty {
                        Text("storage.empty_documents")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(breakdown.largestFiles) { file in
                            Button {
                                router.openDocumentFile(file)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: file.systemImage)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 24, height: 24)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.name)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("Documents/\(file.relativePath)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 8)

                                    Text(ByteFormatter.format(file.size))
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if isLoading {
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("module.detail.storageAnalysis")
        .navigationTitle("module.c4.storage_analysis")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await load()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await load() }
                } label: {
                    Label("common.refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
        .task {
            await load()
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            await container.refreshStorageUsage()
            breakdown = try await container.documentFileService.workspaceBreakdown()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
