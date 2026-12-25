import SwiftUI

public struct HomeView: View {
    private let container: AppContainer
    private let router: AppRouter

    @State private var showQuickNewFileSheet = false
    @State private var quickCreateError: String?

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
    }

    public var body: some View {
        List {
            Section {
                PrivilegedAccessBanner(documentsRootURL: container.documentsRootURL)
            }

            if !container.blockedJournals.isEmpty {
                Section {
                    RecoveryBannerView(journals: container.blockedJournals) { journal in
                        container.selectedRecoveryJournal = journal
                    }
                }
            }

            if let errorMessage = quickCreateError ?? container.lastErrorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            Section("home.section.device_storage") {
                LabeledContent("home.device") {
                    Text("\(container.deviceModelName) · \(container.systemVersionDescription)")
                        .foregroundStyle(.secondary)
                }

                if let usage = container.storageUsage {
                    if usage.totalBytes > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("home.available_space")
                                Spacer()
                                Text("\(ByteFormatter.format(usage.availableBytes)) / \(ByteFormatter.format(usage.totalBytes))")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: usage.usedFraction)
                                .tint(usage.usedFraction > 0.9 ? .red : .accentColor)
                        }
                        .padding(.vertical, 2)
                    }

                    LabeledContent("home.documents_usage") {
                        Text(
                            String(
                                format: NSLocalizedString("home.documents_summary_format", comment: ""),
                                usage.documentsFileCount,
                                usage.documentsFolderCount,
                                ByteFormatter.format(usage.documentsBytes)
                            )
                        )
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("home.deviceSection")

            Section("home.section.quick_actions") {
                Button {
                    router.openFilesRoot()
                } label: {
                    ModuleRow(
                        "home.action.browse_documents",
                        subtitle: "home.action.browse_documents.subtitle",
                        systemImage: "folder.fill",
                        tint: .blue
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.quickAction.openFiles")

                Button {
                    quickCreateError = nil
                    showQuickNewFileSheet = true
                } label: {
                    ModuleRow(
                        "home.action.new_text_file",
                        subtitle: "home.action.new_text_file.subtitle",
                        systemImage: "doc.badge.plus",
                        tint: .accentColor
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.quickAction.newTextFile")

                NavigationLink(value: AppRoute.module(.storageAnalysis)) {
                    ModuleRow(
                        "module.c4.storage_analysis",
                        subtitle: "home.action.storage_analysis.subtitle",
                        systemImage: "chart.pie.fill",
                        tint: .indigo
                    )
                }
                .accessibilityIdentifier("home.quickAction.storageAnalysis")
            }

            if !container.activeTasks.isEmpty {
                Section("home.section.active_tasks") {
                    ForEach(container.activeTasks) { task in
                        NavigationLink(value: AppRoute.taskDetail(taskID: task.id)) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(task.title)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    StatusBadge.forTaskState(task.state)
                                }
                                ProgressView(value: task.progressFraction)
                                    .tint(.accentColor)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
            }

            if let recentFiles = container.storageUsage?.recentFiles, !recentFiles.isEmpty {
                Section("home.section.recent_files") {
                    ForEach(recentFiles) { file in
                        Button {
                            router.openDocumentFile(file, in: .home)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: file.systemImage)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 26, height: 26)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.name)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(ByteFormatter.format(file.size)) · \(file.modifiedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("home.list")
        .navigationTitle("Osmium")
        .refreshable {
            await container.refreshAll()
        }
        .task {
            await container.refreshStorageUsage()
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    router.push(.taskCenter, in: .home)
                } label: {
                    if container.blockedCount > 0 {
                        Label("tasks.title", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    } else if container.activeTaskCount > 0 {
                        Label("tasks.title", systemImage: "checklist.checked")
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Label("tasks.title", systemImage: "checklist")
                    }
                }
                .accessibilityIdentifier("home.toolbar.tasks")
                .accessibilityLabel(Text("tasks.title"))

                Button {
                    Task { await container.refreshAll() }
                } label: {
                    Label("common.refresh", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("home.toolbar.refresh")
                .accessibilityLabel(Text("common.refresh"))
            }
        }
        .sheet(isPresented: $showQuickNewFileSheet) {
            NewTextFileSheet(parentDisplayPath: container.documentsRootURL.path) { fileName, initialContent in
                do {
                    let result = try await container.documentFileService.createTextFile(
                        name: fileName,
                        content: initialContent,
                        inDirectory: ""
                    )
                    quickCreateError = nil
                    await container.refreshStorageUsage()
                    router.push(.fileEditor(relativePath: result.item.relativePath), in: .home)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
        }
    }
}
