import SwiftUI

public struct TaskCenterView: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case all
        case active
        case blocked
        case finished

        var id: String { rawValue }

        var titleKey: LocalizedStringKey {
            switch self {
            case .all: return "tasks.filter.all"
            case .active: return "tasks.filter.active"
            case .blocked: return "tasks.filter.blocked"
            case .finished: return "tasks.filter.finished"
            }
        }
    }

    private let container: AppContainer
    private let router: AppRouter
    @State private var selectedFilter: Filter = .all

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
    }

    private var filteredTasks: [TaskRecord] {
        switch selectedFilter {
        case .all:
            return container.tasks
        case .active:
            return container.tasks.filter { $0.state == .queued || $0.state == .running }
        case .blocked:
            return container.tasks.filter { $0.state == .blockedForManualResolution }
        case .finished:
            return container.tasks.filter { $0.state.isTerminal }
        }
    }

    public var body: some View {
        List {
            if !container.blockedJournals.isEmpty {
                Section {
                    RecoveryBannerView(journals: container.blockedJournals) { journal in
                        container.selectedRecoveryJournal = journal
                    }
                }
            }

            Section {
                Picker("tasks.filter", selection: $selectedFilter) {
                    ForEach(Filter.allCases) { filter in
                        Text(filter.titleKey).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if filteredTasks.isEmpty {
                Section {
                    ContentUnavailableView(
                        "tasks.empty.title",
                        systemImage: "checklist"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else {
                Section {
                    ForEach(filteredTasks) { task in
                        NavigationLink(value: AppRoute.taskDetail(taskID: task.id)) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(task.title)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    StatusBadge.forTaskState(task.state)
                                }

                                HStack {
                                    Text(task.createdAt, style: .relative)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if !task.steps.isEmpty {
                                        Text("\(task.completedStepCount)/\(task.steps.count)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                if task.state == .running || task.state == .queued {
                                    ProgressView(value: task.progressFraction)
                                        .tint(Color.accentColor)
                                }
                            }
                            .frame(minHeight: 44)
                            .padding(.vertical, 2)
                        }
                        .swipeActions(edge: .trailing) {
                            if task.isCancellable && (task.state == .running || task.state == .queued) {
                                Button(role: .destructive) {
                                    Task { await container.cancelTask(id: task.id) }
                                } label: {
                                    Label("common.cancel", systemImage: "xmark.circle")
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("tasks.title")
        .refreshable {
            await container.refreshAll()
        }
    }
}
