import SwiftUI

public struct WriteValidationWorkspaceView: View {
    private let container: AppContainer
    private let router: AppRouter

    @State private var showCreateAlert = false
    @State private var newFileName = ""
    @State private var validationError: String?

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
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

            if let validationError {
                Section("common.error") {
                    Text(validationError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            Section("write_validation.section.scope") {
                LabeledContent("write_validation.directory") {
                    Text("Application Support/Osmium/WriteValidation")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }

            Section("write_validation.section.files") {
                if container.validationFiles.isEmpty {
                    ContentUnavailableView {
                        Label("write_validation.empty.title", systemImage: "doc.text")
                    } actions: {
                        Button("write_validation.action.new_file") {
                            newFileName = "sample.txt"
                            showCreateAlert = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                } else {
                    ForEach(container.validationFiles) { file in
                        NavigationLink(value: AppRoute.writeValidationFile(relativePath: file.relativePath)) {
                            HStack(spacing: 12) {
                                Image(systemName: file.isBlockedForRecovery ? "exclamationmark.triangle.fill" : "doc.text.fill")
                                    .foregroundStyle(file.isBlockedForRecovery ? Color.red : Color.accentColor)
                                    .frame(width: 28, height: 28)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.name)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    Text("\(ByteFormatter.format(file.bytes)) · \(HashFormatter.short(file.sha256))")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 8)

                                if file.isBlockedForRecovery {
                                    StatusBadge("task.state.blocked", tone: .critical)
                                } else {
                                    Text("\(file.versionCount)")
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel(
                                            Text(String(
                                                format: NSLocalizedString("write_validation.a11y.versions_count", comment: ""),
                                                file.versionCount
                                            ))
                                        )
                                }
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("write_validation.title")
        .refreshable {
            await container.refreshAll()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    validationError = nil
                    newFileName = ""
                    showCreateAlert = true
                } label: {
                    Label("write_validation.action.new_file", systemImage: "plus")
                }
                .accessibilityLabel(Text("write_validation.action.new_file"))
            }
        }
        .alert("write_validation.create.title", isPresented: $showCreateAlert) {
            TextField("write_validation.create.placeholder", text: $newFileName)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("common.cancel", role: .cancel) {}
            Button("common.create") {
                openNewFile()
            }
        }
        .task {
            await container.refreshAll()
        }
    }

    private func openNewFile() {
        let candidate = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let validName = try container.writeValidationUseCase.validateFileName(candidate)
            validationError = nil
            router.push(.writeValidationFile(relativePath: validName))
        } catch {
            validationError = error.localizedDescription
        }
    }
}
