import SwiftUI

extension ThemePackage {
    /// Accent color for the current color scheme, falling back to the
    /// first glow / base color when the theme declares no accent.
    func accentColor(dark: Bool) -> Color? {
        let appearance = appearance(dark: dark)
        let color = appearance.accent ?? appearance.glows.first ?? appearance.baseTop
        return Color(
            red: Double(color.red) / 255,
            green: Double(color.green) / 255,
            blue: Double(color.blue) / 255,
            opacity: Double(color.alpha) / 255
        )
    }
}

public struct ThemeLibraryView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var model: ThemeLibraryViewModel

    @State private var isImporting = false

    public init(repository: any ThemeRepositoryProtocol) {
        _model = State(initialValue: ThemeLibraryViewModel(repository: repository))
    }

    public var body: some View {
        List {
            if let loadError = model.loadError {
                Section("common.error") {
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("themes.loadError")
                }
            }

            librarySection
            importSection
            draftSection
            if let receipt = model.applyReceipt { installReceiptSection(receipt) }
            if let receipt = model.restoreReceipt { restoreReceiptSection(receipt) }
            if let report = model.digestReport { digestSection(report) }
            if let share = model.exportShare { exportSection(share) }
            outcomeSection
        }
        .listStyle(.insetGrouped)
        .tint(model.activeTheme?.accentColor(dark: colorScheme == .dark))
        .accessibilityIdentifier("module.detail.themeLibrary")
        .navigationTitle("module.e5.theme_library")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.hasModifiedDraft {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.apply") {
                        Task { await model.apply() }
                    }
                    .disabled(!model.canApply)
                    .accessibilityIdentifier("themes.apply")
                }
            }
        }
        .task { await model.refresh() }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.osmiumTransferDocument],
            allowsMultipleSelection: false
        ) { result in
            // Only Sendable values are captured across the async hop.
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { @MainActor in
                    await model.prepareImport(from: url)
                }
            case .failure(let error):
                let message = SettingsTransferErrorText.describe(error)
                Task { @MainActor in
                    model.reportImportPickerFailure(message: message)
                }
            }
        }
    }

    // MARK: - Library

    private var librarySection: some View {
        Section {
            if model.isLoading && model.themes.isEmpty {
                ProgressView("themes.loading")
            } else if model.isEmptyLibrary {
                VStack(alignment: .leading, spacing: 6) {
                    Text("themes.empty.title")
                        .font(.subheadline.weight(.medium))
                    Text("themes.empty.message")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("themes.empty")
            } else {
                ForEach(model.themes) { theme in
                    themeRow(theme)
                }
            }

            LabeledContent("themes.active") {
                Text(model.activeThemeID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } header: {
            Text("themes.section.library")
        } footer: {
            Text("themes.footer.library")
        }
    }

    private func themeRow(_ theme: ThemePackage) -> some View {
        let isDraftActive = model.draftActiveIdentifier == theme.identifier
        return Button {
            model.selectTheme(theme.identifier)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isDraftActive ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isDraftActive ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(theme.name)
                        .foregroundStyle(.primary)
                    Text([theme.author, theme.builtIn ? NSLocalizedString("themes.built_in", comment: "") : nil]
                        .compactMap { $0 }
                        .joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(theme.digest.byteCount) B · \(HashFormatter.short(theme.digest.canonicalJSONSHA256))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if theme.identifier == model.activeThemeID {
                    StatusBadge("themes.badge.active", systemImage: "checkmark.seal.fill", tone: .positive)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("themes.row.\(theme.identifier)")
        .contextMenu {
            Button {
                Task { await model.exportTheme(id: theme.identifier) }
            } label: {
                Label("themes.action.export", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("themes.export.\(theme.identifier)")
            Button {
                Task { await model.verifyTheme(id: theme.identifier) }
            } label: {
                Label("themes.action.verify", systemImage: "checkmark.shield")
            }
            .accessibilityIdentifier("themes.verify.\(theme.identifier)")
            if !theme.builtIn {
                Button(role: .destructive) {
                    model.stageDelete(identifier: theme.identifier)
                } label: {
                    Label("common.delete", systemImage: "trash")
                }
                .accessibilityIdentifier("themes.delete.\(theme.identifier)")
            }
        }
    }

    // MARK: - Import

    private var importSection: some View {
        Section {
            Button {
                isImporting = true
            } label: {
                Label("themes.action.import", systemImage: "square.and.arrow.down")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("themes.import")

            if model.isReadingDocument {
                ProgressView("themes.reading")
            }
            if let draftError = model.draftError {
                Text(draftError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("themes.draftError")
            }

            TextField(
                "themes.import.export_name",
                text: Binding(
                    get: { model.exportNameDraft },
                    set: { model.setExportNameDraft($0) }
                )
            )
            .autocorrectionDisabled()
            .accessibilityIdentifier("themes.exportName")

            if let exportError = model.exportError {
                Text(exportError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("themes.exportError")
            }
            if let verifyError = model.verifyError {
                Text(verifyError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("themes.verifyError")
            }

            Button {
                Task { await model.refresh() }
            } label: {
                Label("common.refresh", systemImage: "arrow.clockwise")
            }
            .disabled(model.isOperating)
            .accessibilityIdentifier("themes.refresh")
        } header: {
            Text("themes.section.import")
        } footer: {
            Text("themes.footer.import")
        }
    }

    // MARK: - Draft

    private var draftSection: some View {
        Section {
            if let pending = model.pendingInstall {
                pendingInstallPreview(pending)
            }
            if model.queuedIntents.isEmpty {
                Text("themes.draft.empty")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("themes.draftEmpty")
            } else {
                ForEach(model.queuedIntents) { intent in
                    intentRow(intent)
                }
            }

            if model.canStageRestorePrevious {
                Button {
                    model.stageRestorePreviousInstallation()
                } label: {
                    Label("themes.action.restore_previous", systemImage: "arrow.uturn.backward.circle")
                }
                .disabled(model.isApplying)
                .accessibilityIdentifier("themes.restorePrevious")
            }

            Button {
                model.stageRestoreDefault()
            } label: {
                Label("themes.action.restore_default", systemImage: "arrow.counterclockwise")
            }
            .disabled(model.isApplying)
            .accessibilityIdentifier("themes.restoreDefault")

            if !model.queuedIntents.isEmpty {
                Button("themes.action.discard", role: .destructive) {
                    model.discardDraft()
                }
                .accessibilityIdentifier("themes.discard")
            }
        } header: {
            Text("themes.section.draft")
        } footer: {
            Text("themes.footer.draft")
        }
    }

    private func pendingInstallPreview(_ pending: ThemeLibraryViewModel.PendingInstall) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("themes.import.file", value: pending.fileName)
            LabeledContent("themes.import.name", value: pending.parsed.name)
            if let author = pending.parsed.author {
                LabeledContent("themes.import.author", value: author)
            }
            LabeledContent("themes.import.identifier") {
                Text(pending.parsed.identifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            LabeledContent("themes.import.bytes", value: "\(pending.parsed.digest.byteCount)")
            LabeledContent("themes.import.digest") {
                Text(pending.parsed.digest.rawPayloadSHA256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("themes.import.appearance") {
                Text(pending.parsed.hasExplicitDark && pending.parsed.hasExplicitLight
                    ? NSLocalizedString("themes.appearance.both", comment: "")
                    : NSLocalizedString("themes.appearance.single", comment: ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Toggle(
                "themes.import.activate",
                isOn: Binding(
                    get: { pending.activate },
                    set: { model.setActivateOnInstall($0) }
                )
            )
            .accessibilityIdentifier("themes.activateOnInstall")
        }
        .accessibilityIdentifier("themes.pendingInstall")
    }

    private func intentRow(_ intent: ThemeLibraryViewModel.WriteIntent) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "tray.full")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(Self.intentTitle(intent))
                    .font(.subheadline)
                if let subject = intent.subjectIdentifier {
                    Text(subject)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            Button(role: .destructive) {
                model.removeIntent(intent)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("themes.intent.remove.\(intent.slot)")
        }
        .accessibilityIdentifier("themes.intent.\(intent.slot)")
    }

    private static func intentTitle(_ intent: ThemeLibraryViewModel.WriteIntent) -> LocalizedStringKey {
        switch intent {
        case .install: return "themes.intent.install"
        case .setActive: return "themes.intent.set_active"
        case .delete: return "themes.intent.delete"
        case .restorePreviousInstallation: return "themes.intent.restore_previous"
        case .restoreDefault: return "themes.intent.restore_default"
        }
    }

    // MARK: - Receipts

    private func installReceiptSection(_ receipt: ThemeInstallReceipt) -> some View {
        Section {
            LabeledContent("themes.receipt.identifier") {
                Text(receipt.theme.identifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            LabeledContent("themes.receipt.previous_active", value: receipt.previousActiveThemeID)
            LabeledContent("themes.receipt.replaced") {
                Text(receipt.replacedPreviousIdentifier ?? NSLocalizedString("common.absent", comment: ""))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            LabeledContent("themes.receipt.digest") {
                Text(receipt.theme.digest.rawPayloadSHA256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("themes.receipt.path") {
                Text(receipt.installedFilePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        } header: {
            Text("themes.section.receipt")
        } footer: {
            Text("themes.footer.receipt")
        }
    }

    private func restoreReceiptSection(_ receipt: ThemeRestoreReceipt) -> some View {
        Section {
            LabeledContent("themes.restore.active", value: receipt.activeThemeID)
            LabeledContent("themes.restore.removed") {
                Text(receipt.removedImportedIdentifier ?? NSLocalizedString("common.absent", comment: ""))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            if receipt.fellBackToBuiltIn {
                StatusBadge("themes.restore.fell_back", systemImage: "arrow.uturn.backward", tone: .warning)
            }
            if let restored = receipt.restoredTheme {
                LabeledContent("themes.restore.restored", value: restored.name)
            }
        } header: {
            Text("themes.section.restore_receipt")
        } footer: {
            Text(receipt.fellBackToBuiltIn
                ? NSLocalizedString("themes.footer.restore_built_in", comment: "")
                : NSLocalizedString("themes.footer.restore", comment: ""))
        }
    }

    private struct DigestRow: Identifiable {
        let section: String
        let digest: String
        var id: String { section }
    }

    private static func digestRows(_ digest: ThemeResourceDigest) -> [DigestRow] {
        digest.sectionDigests
            .sorted { $0.key < $1.key }
            .map { DigestRow(section: $0.key, digest: $0.value) }
    }

    private func digestSection(_ report: ThemeLibraryViewModel.DigestReport) -> some View {
        Section("themes.section.digest") {
            LabeledContent("themes.digest.identifier") {
                Text(report.identifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            LabeledContent("themes.digest.algorithm", value: report.digest.algorithm)
            LabeledContent("themes.digest.raw") {
                Text(report.digest.rawPayloadSHA256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("themes.digest.canonical") {
                Text(report.digest.canonicalJSONSHA256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent("themes.digest.bytes", value: "\(report.digest.byteCount)")
            ForEach(Self.digestRows(report.digest)) { row in
                HStack(alignment: .firstTextBaseline) {
                    Text(row.section)
                    Spacer(minLength: 8)
                    Text(row.digest)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func exportSection(_ share: ThemeLibraryViewModel.ExportShare) -> some View {
        Section("themes.section.export") {
            LabeledContent("themes.export.file", value: share.fileName)
            LabeledContent("themes.export.bytes", value: "\(share.byteCount)")
            LabeledContent("themes.export.digest") {
                Text(share.sha256)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            ShareLink(item: share.url) {
                Label("themes.action.share", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("themes.share")
        }
    }

    // MARK: - Outcome

    private var outcomeSection: some View {
        Section {
            if let applyError = model.applyError {
                Text(applyError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("themes.applyError")
            }
            ForEach(model.outcomes) { outcome in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: outcome.isFailure ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(outcome.isFailure
                            ? StatusTone.critical.foregroundColor
                            : StatusTone.positive.foregroundColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.intentTitle(outcome.intent))
                        if let reason = outcome.reason {
                            Text(reason)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .accessibilityIdentifier("themes.outcome.\(outcome.intent.slot)")
            }
            if model.didApplySuccessfully {
                StatusBadge("themes.message.applied", systemImage: "checkmark.seal.fill", tone: .positive)
                    .accessibilityIdentifier("themes.applied")
            }
        } header: {
            Text("themes.section.outcome")
        } footer: {
            Text("themes.footer.outcome")
        }
    }
}
