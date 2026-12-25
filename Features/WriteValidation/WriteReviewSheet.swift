import SwiftUI

public struct WriteReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var viewModel: WriteValidationViewModel

    public init(viewModel: WriteValidationViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("task.detail.target") {
                    LabeledContent("write_validation.file", value: viewModel.relativePath)
                }

                if let diff = viewModel.pendingDiff {
                    Section("write_validation.review.diff") {
                        DiffPreviewView(diff: diff)
                            .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
                    }
                }

                Section {
                    Text("write_validation.review.confirmation_note")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage = viewModel.errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("write_validation.review.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        dismiss()
                    }
                    .disabled(viewModel.isWriting)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            if await viewModel.commitWrite() {
                                dismiss()
                            }
                        }
                    } label: {
                        if viewModel.isWriting {
                            ProgressView()
                        } else {
                            Text("write_validation.action.confirm_write")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(viewModel.isWriting || viewModel.isBlocked)
                }
            }
        }
    }
}
