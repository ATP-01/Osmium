import SwiftUI

public struct WriteValidationEditorView: View {
    @State private var viewModel: WriteValidationViewModel
    private let container: AppContainer
    private let router: AppRouter
    @State private var showReviewSheet = false

    public init(relativePath: String, container: AppContainer, router: AppRouter) {
        self._viewModel = State(initialValue: WriteValidationViewModel(relativePath: relativePath, container: container))
        self.container = container
        self.router = router
    }

    public var body: some View {
        List {
            if let blocked = viewModel.blockedJournal {
                Section {
                    RecoveryBannerView(journals: [blocked]) { journal in
                        container.selectedRecoveryJournal = journal
                    }
                }
            }

            if let errorMessage = viewModel.errorMessage {
                Section("common.error") {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            if let receipt = viewModel.lastReceipt {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundStyle(.green)
                        Text("write_validation.verified")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(HashFormatter.short(receipt.verifiedHash))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                }
            }

            Section {
                HStack {
                    if viewModel.isNewFile {
                        StatusBadge("diff.new_file", systemImage: "doc.badge.plus", tone: .accent)
                    } else {
                        Text(HashFormatter.short(viewModel.snapshot.sha256))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(ByteFormatter.format(Int64(viewModel.draftText.utf8.count)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                TextEditor(text: $viewModel.draftText)
                    .font(.body.monospaced())
                    .frame(minHeight: 220)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(viewModel.isBlocked || viewModel.isWriting)
                    .accessibilityLabel(Text("write_validation.editor.content"))
            } header: {
                Text("write_validation.editor.content")
            }

            Section {
                NavigationLink(value: AppRoute.versionLibrary(assetID: viewModel.asset.id)) {
                    ModuleRow(
                        "versions.title",
                        systemImage: "clock.arrow.circlepath",
                        tint: .green,
                        trailingText: "\(viewModel.versions.count)"
                    )
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(viewModel.relativePath)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if viewModel.hasUnsavedChanges && !viewModel.isNewFile {
                    Button("common.revert") {
                        viewModel.revertDraft()
                    }
                    .disabled(viewModel.isWriting)
                }

                Button("write_validation.action.review") {
                    Task {
                        if await viewModel.prepareReview() {
                            showReviewSheet = true
                        }
                    }
                }
                .fontWeight(.semibold)
                .disabled(!viewModel.hasUnsavedChanges || viewModel.isBlocked || viewModel.isWriting)
            }
        }
        .sheet(isPresented: $showReviewSheet) {
            WriteReviewSheet(viewModel: viewModel)
        }
        .task(id: viewModel.relativePath) {
            await viewModel.load()
        }
        .onChange(of: container.blockedJournals) { _, _ in
            Task { await viewModel.load() }
        }
    }
}
