import SwiftUI

/// Osmium configuration export. The Facet-era import / portable
/// export / preference-restriction surfaces were removed in 0.3.5;
/// the migration engine underneath is unchanged.
public struct ConfigTransferView: View {
    @State private var model: ConfigTransferViewModel

    public init(
        engine: any ConfigMigrationProtocol,
        journalReader: (any ConfigMigrationJournalReading)? = nil
    ) {
        _model = State(
            initialValue: ConfigTransferViewModel(engine: engine, journalReader: journalReader)
        )
    }

    public var body: some View {
        List {
            if let loadError = model.loadError {
                Section("common.error") {
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("config.loadError")
                }
            }

            storeSection
            exportSection
            if let share = model.exportShare { exportResultSection(share) }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("module.detail.configTransfer")
        .navigationTitle("module.e6.config_transfer")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refresh() }
    }

    private var storeSection: some View {
        Section {
            if model.isLoading && model.inspection == nil {
                ProgressView("config.loading")
            }

            if let inspection = model.inspection {
                LabeledContent("config.store.schema", value: "\(inspection.schemaVersion)")
                if case .readOnlyFutureVersion(let found, let maxSupported) = inspection.accessMode {
                    StatusBadge("config.store.read_only", systemImage: "lock.fill", tone: .warning)
                    Text(
                        String(
                            format: NSLocalizedString("config.store.read_only.detail", comment: ""),
                            found,
                            maxSupported
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    StatusBadge("config.store.read_write", systemImage: "checkmark.circle.fill", tone: .positive)
                }
            }

            if let snapshot = model.snapshot {
                LabeledContent("config.store.tools", value: "\(snapshot.toolConfigs.count)")
                LabeledContent("config.store.presets", value: "\(snapshot.statusPresets.count)")
                LabeledContent("config.store.updated") {
                    Text(snapshot.updatedAt, format: .dateTime)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                Task { await model.refresh() }
            } label: {
                Label("common.refresh", systemImage: "arrow.clockwise")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("config.refresh")
        } header: {
            Text("config.section.store")
        } footer: {
            Text("config.footer.store")
        }
    }

    private var exportSection: some View {
        Section {
            if model.isExporting {
                ProgressView("config.exporting")
            }
            if let exportError = model.exportError {
                Text(exportError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("config.exportError")
            }

            Button {
                Task { await model.exportConfiguration(format: .osmiumBundleV1) }
            } label: {
                Label("config.action.export_osmium", systemImage: "square.and.arrow.up")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("config.exportOsmium")
        } header: {
            Text("config.section.export")
        } footer: {
            Text("config.footer.export")
        }
    }

    private func exportResultSection(_ share: ConfigTransferViewModel.ExportShare) -> some View {
        Section("config.section.export_result") {
            LabeledContent("config.export.file", value: share.fileName)
            LabeledContent("config.export.bytes", value: "\(share.byteCount)")
            LabeledContent("config.export.entries", value: "\(share.entryCount)")
            ShareLink(item: share.url) {
                Label("config.action.share", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("config.share")
        }
    }
}
