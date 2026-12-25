import SwiftUI

public struct TaskDetailView: View {
    private let taskID: UUID
    private let container: AppContainer
    @State private var journal: WriteTransactionJournal?

    public init(taskID: UUID, container: AppContainer) {
        self.taskID = taskID
        self.container = container
    }

    private var task: TaskRecord? {
        container.tasks.first { $0.id == taskID }
    }

    public var body: some View {
        Group {
            if let task {
                List {
                    Section("task.detail.summary") {
                        LabeledContent("task.detail.target", value: task.title)
                        LabeledContent("task.detail.state") {
                            StatusBadge.forTaskState(task.state)
                        }
                        LabeledContent("task.detail.created") {
                            Text(task.createdAt, format: .dateTime)
                                .foregroundStyle(.secondary)
                        }
                        if let journal {
                            LabeledContent("task.detail.journal_phase") {
                                StatusBadge.forTransactionPhase(journal.phase)
                            }
                        }
                    }

                    if let errorSummary = task.errorSummary {
                        Section("common.error") {
                            Text(errorSummary)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }

                    if let journal, journal.needsManualResolution {
                        Section {
                            Button {
                                container.selectedRecoveryJournal = journal
                            } label: {
                                Label("recovery.action.resolve", systemImage: "exclamationmark.triangle.fill")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .tint(.red)
                        }
                    }

                    if task.isCancellable && (task.state == .running || task.state == .queued) {
                        Section {
                            Button(role: .destructive) {
                                Task { await container.cancelTask(id: task.id) }
                            } label: {
                                Label("common.cancel", systemImage: "xmark.circle")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                        }
                    }

                    if !task.steps.isEmpty {
                        Section("task.detail.steps") {
                            ForEach(task.steps) { step in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 10) {
                                        stepIcon(for: step.status)
                                        Text(step.name)
                                            .font(.subheadline.weight(.medium))
                                        Spacer()
                                        if let hash = step.afterHash ?? step.beforeHash {
                                            Text(HashFormatter.short(hash))
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if let detail = step.detail {
                                        Text(detail)
                                            .font(.caption)
                                            .foregroundStyle(step.status == .failed ? Color.red : Color.secondary)
                                    }
                                }
                                .frame(minHeight: 44)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            } else {
                ContentUnavailableView("task.detail.not_found", systemImage: "questionmark.circle")
            }
        }
        .navigationTitle("task.detail.title")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: task?.transactionID) {
            if let txID = task?.transactionID {
                journal = await container.journal(id: txID)
            }
        }
    }

    @ViewBuilder
    private func stepIcon(for status: StepStatus) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        case .skipped:
            Image(systemName: "minus.circle")
                .foregroundStyle(.secondary)
        }
    }
}
