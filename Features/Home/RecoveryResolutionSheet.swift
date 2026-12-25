import SwiftUI

public struct RecoveryResolutionSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let journal: WriteTransactionJournal
    private let container: AppContainer

    @State private var isResolving = false
    @State private var errorMessage: String?

    public init(journal: WriteTransactionJournal, container: AppContainer) {
        self.journal = journal
        self.container = container
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("recovery.sheet.conflict") {
                    LabeledContent("task.detail.target", value: journal.relativePath)
                    LabeledContent("task.detail.journal_phase") {
                        StatusBadge.forTransactionPhase(journal.phase)
                    }
                    LabeledContent("recovery.sheet.before_sha") {
                        Text(HashFormatter.short(journal.beforeHash))
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("recovery.sheet.after_sha") {
                        Text(HashFormatter.short(journal.afterHash))
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("recovery.sheet.observed_sha") {
                        Text(HashFormatter.short(journal.observedHashAtRecovery))
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Text(
                        journal.recoveryDiagnosis == .nonLocalScope
                            ? "recovery.sheet.non_local_warning"
                            : "recovery.sheet.warning"
                    )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }

                Section("recovery.sheet.actions") {
                    Button {
                        Task { await resolve(choice: .keepExternal) }
                    } label: {
                        Label("recovery.choice.keep_external", systemImage: "doc.badge.gearshape")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(minHeight: 44)
                    }
                    .disabled(isResolving)

                    Button(role: .destructive) {
                        Task { await resolve(choice: .forceRestoreBackup) }
                    } label: {
                        Label("recovery.choice.force_restore", systemImage: "arrow.uturn.backward.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(minHeight: 44)
                    }
                    .disabled(isResolving || journal.recoveryDiagnosis == .nonLocalScope)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("recovery.sheet.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.close") {
                        dismiss()
                    }
                    .disabled(isResolving)
                }
            }
        }
    }

    private func resolve(choice: ManualRecoveryChoice) async {
        isResolving = true
        errorMessage = nil
        defer { isResolving = false }

        do {
            try await container.resolveBlockedJournal(transactionID: journal.id, choice: choice)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
