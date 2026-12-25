import Foundation
import Observation

/// Page-local draft state for configuration transfer.
///
/// Importing a document, choosing the source hint, and toggling import options only prepare a
/// preview. `apply()` is the only call that reaches `migrate(...)` or
/// `resumeInterruptedMigrationIfNeeded()`.
@MainActor
@Observable
public final class ConfigTransferViewModel {
    public struct PendingImport: Sendable, Hashable {
        public let fileName: String
        public let data: Data
    }

    public enum WriteIntent: Sendable, Hashable, Identifiable {
        case migrate(PendingImport)
        case resumeInterrupted

        public var slot: String {
            switch self {
            case .migrate: return "migrate"
            case .resumeInterrupted: return "resume-interrupted"
            }
        }

        public var id: String { slot }
    }

    public struct IntentOutcome: Identifiable, Sendable, Hashable {
        public let id = UUID()
        public let intent: WriteIntent
        public let isFailure: Bool
        public let reason: String?
    }

    public struct ExportShare: Identifiable, Sendable, Hashable {
        public let id = UUID()
        public let url: URL
        public let format: ConfigExportFormat
        public let fileName: String
        public let byteCount: Int
        public let sha256: String
        public let entryCount: Int
    }

    private let engine: any ConfigMigrationProtocol
    private let journalReader: (any ConfigMigrationJournalReading)?

    // Inspected store state (read-only)
    public private(set) var inspection: ConfigStoreInspection?
    public private(set) var snapshot: OsmiumConfigState?
    public private(set) var journal: ConfigMigrationJournalEntry?

    // Draft state (page-local until Apply)
    public private(set) var queuedIntents: [WriteIntent] = []
    public private(set) var sourceHint: UpstreamToolSource?
    public private(set) var supportsStatusBarArchive = true
    public private(set) var replaceStatusPresets = true
    public private(set) var restrictFacetPreferences = false
    public private(set) var allowedFacetPreferenceKeys: Set<String> = []
    public private(set) var migrationIDDraft: String = ""

    // Preview (never presented as success)
    public private(set) var preview: ConfigImportPreview?

    // Receipts
    public private(set) var receipt: ConfigMigrationReceipt?
    public private(set) var resumeReceipt: ConfigMigrationReceipt?
    public private(set) var exportShare: ExportShare?
    public private(set) var outcomes: [IntentOutcome] = []

    // Busy flags
    public private(set) var isLoading = false
    public private(set) var isReadingDocument = false
    public private(set) var isPreviewing = false
    public private(set) var isApplying = false
    public private(set) var isExporting = false
    public private(set) var isBusy = false

    // Errors
    public private(set) var loadError: String?
    public private(set) var draftError: String?
    public private(set) var previewError: String?
    public private(set) var applyError: String?
    public private(set) var exportError: String?

    public private(set) var didApplySuccessfully = false

    public init(
        engine: any ConfigMigrationProtocol,
        journalReader: (any ConfigMigrationJournalReading)? = nil
    ) {
        self.engine = engine
        self.journalReader = journalReader
    }

    // MARK: - Derived state

    public var isOperating: Bool { isBusy || isApplying }

    public var pendingImport: PendingImport? {
        for intent in queuedIntents {
            if case .migrate(let pending) = intent { return pending }
        }
        return nil
    }

    public var hasModifiedDraft: Bool {
        !queuedIntents.isEmpty
    }

    public var canApply: Bool {
        guard hasModifiedDraft, !isOperating else { return false }
        for intent in queuedIntents {
            if case .migrate = intent {
                // A migration is only submittable once a real preview exists and is applicable.
                guard let preview, preview.canApply else { return false }
            }
        }
        return true
    }

    public var hasInterruptedMigration: Bool {
        journal?.state == .inProgress
    }

    public var isResumeQueued: Bool {
        queuedIntents.contains { $0.slot == WriteIntent.resumeInterrupted.slot }
    }

    public var importOptions: ConfigImportOptions {
        ConfigImportOptions(
            supportsStatusBarArchive: supportsStatusBarArchive,
            allowedFacetPreferenceKeys: restrictFacetPreferences ? allowedFacetPreferenceKeys : nil,
            replaceStatusPresets: replaceStatusPresets
        )
    }

    public var exportOptions: ConfigExportOptions {
        ConfigExportOptions(
            supportsStatusBarArchive: supportsStatusBarArchive,
            allowedFacetPreferenceKeys: restrictFacetPreferences ? allowedFacetPreferenceKeys : nil
        )
    }

    public var resolvedMigrationID: String? {
        let trimmed = migrationIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Draft mutators

    public func setSourceHint(_ hint: UpstreamToolSource?) {
        guard !isOperating else { return }
        sourceHint = hint
    }

    public func setSupportsStatusBarArchive(_ isOn: Bool) {
        guard !isOperating else { return }
        supportsStatusBarArchive = isOn
    }

    public func setReplaceStatusPresets(_ isOn: Bool) {
        guard !isOperating else { return }
        replaceStatusPresets = isOn
    }

    public func setRestrictFacetPreferences(_ isOn: Bool) {
        guard !isOperating else { return }
        restrictFacetPreferences = isOn
    }

    public func setFacetPreferenceKey(_ key: String, allowed: Bool) {
        guard !isOperating else { return }
        if allowed {
            allowedFacetPreferenceKeys.insert(key)
        } else {
            allowedFacetPreferenceKeys.remove(key)
        }
    }

    public func setMigrationIDDraft(_ value: String) {
        guard !isOperating else { return }
        migrationIDDraft = value
    }

    public func stageResumeInterrupted() {
        guard !isOperating else { return }
        var next = queuedIntents.filter { $0.slot != WriteIntent.resumeInterrupted.slot }
        next.append(.resumeInterrupted)
        queuedIntents = next
        applyError = nil
        draftError = nil
        didApplySuccessfully = false
    }

    public func removeIntent(_ intent: WriteIntent) {
        guard !isApplying else { return }
        queuedIntents.removeAll { $0.slot == intent.slot }
        if case .migrate = intent {
            preview = nil
            previewError = nil
        }
    }

    public func discardDraft() {
        guard !isApplying else { return }
        queuedIntents = []
        preview = nil
        previewError = nil
        draftError = nil
        applyError = nil
        migrationIDDraft = ""
        didApplySuccessfully = false
    }

    // MARK: - Immediate read-only operations

    public func refresh() async {
        guard !isOperating else { return }
        await reload()
    }

    public func reportImportPickerFailure(message: String) {
        draftError = message
    }

    /// Reads a document and stages a migration intent. No engine mutation happens here.
    public func prepareImport(from url: URL) async {
        guard !isOperating else { return }
        isReadingDocument = true
        isBusy = true
        draftError = nil
        previewError = nil
        applyError = nil
        var imported: PendingImport?
        do {
            let data = try SettingsDocumentReader.readData(
                from: url,
                byteLimit: ConfigBundleCodec.maxByteLimit
            )
            imported = PendingImport(fileName: url.lastPathComponent, data: data)
        } catch {
            draftError = SettingsTransferErrorText.describe(error)
        }
        isReadingDocument = false
        isBusy = false

        guard let imported else { return }
        var next = queuedIntents.filter { intent in
            if case .migrate = intent { return false }
            return true
        }
        next.insert(.migrate(imported), at: 0)
        queuedIntents = next
        preview = nil
        receipt = nil
        outcomes = []
        didApplySuccessfully = false
        await refreshPreview()
    }

    /// Recomputes the preview from the current draft options. Read-only on the engine.
    public func refreshPreview() async {
        guard !isOperating, let pending = pendingImport else { return }
        isPreviewing = true
        isBusy = true
        previewError = nil
        defer {
            isPreviewing = false
            isBusy = false
        }
        do {
            preview = try await engine.previewImport(
                data: pending.data,
                sourceHint: sourceHint,
                options: importOptions
            )
        } catch {
            preview = nil
            previewError = SettingsTransferErrorText.describe(error)
        }
    }

    public func exportConfiguration(format: ConfigExportFormat) async {
        guard !isOperating else { return }
        isExporting = true
        isBusy = true
        exportError = nil
        exportShare = nil
        defer {
            isExporting = false
            isBusy = false
        }
        do {
            let package = try await engine.exportConfig(format: format, options: exportOptions)
            // Independent reread of the exported bytes before sharing.
            let rereadDigest = ConfigBundleCodec.sha256Hex(package.data)
            guard rereadDigest == package.sha256 else {
                throw SettingsTransferVerificationError.configStoreDigestMismatch(
                    expected: package.sha256,
                    actual: rereadDigest
                )
            }
            _ = try ConfigBundleCodec.decode(
                package.data,
                sourceHint: format == .facetPortableV1 ? .facet : .osmium,
                options: ConfigImportOptions(
                    supportsStatusBarArchive: supportsStatusBarArchive,
                    allowedFacetPreferenceKeys: restrictFacetPreferences ? allowedFacetPreferenceKeys : nil
                )
            )
            let fileName = Self.exportFileName(format: format)
            let url = try SettingsExportFileWriter.write(
                package.data,
                fileName: fileName,
                expectedSHA256: package.sha256
            )
            exportShare = ExportShare(
                url: url,
                format: format,
                fileName: fileName,
                byteCount: package.data.count,
                sha256: package.sha256,
                entryCount: package.entryCount
            )
        } catch {
            exportError = SettingsTransferErrorText.describe(error)
        }
    }

    // MARK: - Apply

    /// Runs the queued write intents in order. A failed intent stays queued together with every
    /// intent behind it so a retry never re-runs a write that already succeeded.
    public func apply() async {
        guard canApply else { return }
        isApplying = true
        applyError = nil
        receipt = nil
        resumeReceipt = nil
        outcomes = []
        didApplySuccessfully = false
        defer { isApplying = false }

        var remaining = queuedIntents
        var failureReason: String?

        while !remaining.isEmpty {
            let intent = remaining.removeFirst()
            do {
                try await perform(intent)
                outcomes.append(IntentOutcome(intent: intent, isFailure: false, reason: nil))
            } catch {
                let reason = SettingsTransferErrorText.describe(error)
                failureReason = reason
                outcomes.append(IntentOutcome(intent: intent, isFailure: true, reason: reason))
                // Keep the failed intent first so a retry resumes exactly where it stopped.
                remaining.insert(intent, at: 0)
                break
            }
        }

        queuedIntents = remaining
        if !queuedIntents.contains(where: { intent in
            if case .migrate = intent { return true }
            return false
        }) {
            preview = nil
        }

        // `reload()` runs with `isBusy` raised, so it is allowed while `isApplying` is still true.
        await reload()

        if let failureReason {
            applyError = failureReason
        } else {
            didApplySuccessfully = true
        }
    }

    private func perform(_ intent: WriteIntent) async throws {
        switch intent {
        case .migrate(let pending):
            // Re-derive the preview from the exact options being submitted so a stale preview is
            // never presented as the outcome of this migration.
            let freshPreview = try await engine.previewImport(
                data: pending.data,
                sourceHint: sourceHint,
                options: importOptions
            )
            preview = freshPreview
            guard freshPreview.canApply else {
                throw ConfigMigrationError.futureSchemaReadOnly(
                    foundVersion: freshPreview.schemaVersion,
                    maxSupportedVersion: OsmiumConfigState.currentSchemaVersion
                )
            }

            let result = try await engine.migrate(
                data: pending.data,
                sourceHint: sourceHint,
                migrationID: resolvedMigrationID,
                options: importOptions
            )

            // Independent reread: the on-disk store must match the receipt digest and record the migration.
            let inspectionAfter = try await engine.inspectStore()
            guard inspectionAfter.rawSHA256 == result.resultingStoreSHA256 else {
                throw SettingsTransferVerificationError.configStoreDigestMismatch(
                    expected: result.resultingStoreSHA256,
                    actual: inspectionAfter.rawSHA256 ?? "absent"
                )
            }
            let reread = try await engine.currentSnapshot()
            guard reread.appliedMigrationIDs.contains(result.migrationID) else {
                throw SettingsTransferVerificationError.migrationNotRecorded(result.migrationID)
            }
            receipt = result
            inspection = inspectionAfter
            snapshot = reread
            migrationIDDraft = ""

        case .resumeInterrupted:
            guard let resumed = try await engine.resumeInterruptedMigrationIfNeeded() else {
                throw SettingsTransferVerificationError.nothingToResume
            }
            let inspectionAfter = try await engine.inspectStore()
            guard inspectionAfter.rawSHA256 == resumed.resultingStoreSHA256 else {
                throw SettingsTransferVerificationError.configStoreDigestMismatch(
                    expected: resumed.resultingStoreSHA256,
                    actual: inspectionAfter.rawSHA256 ?? "absent"
                )
            }
            let reread = try await engine.currentSnapshot()
            guard reread.appliedMigrationIDs.contains(resumed.migrationID) else {
                throw SettingsTransferVerificationError.migrationNotRecorded(resumed.migrationID)
            }
            resumeReceipt = resumed
            inspection = inspectionAfter
            snapshot = reread
        }
    }

    // MARK: - Helpers

    /// Re-reads the store. Deliberately not guarded by `isOperating` so Apply can refresh the page
    /// after its own work while `isApplying` is still raised.
    private func reload() async {
        isLoading = true
        isBusy = true
        loadError = nil
        defer {
            isLoading = false
            isBusy = false
        }
        do {
            let inspected = try await engine.inspectStore()
            inspection = inspected
            do {
                snapshot = try await engine.currentSnapshot()
            } catch {
                // A future-version store is legitimately read-only; keep the inspection without a snapshot.
                snapshot = nil
            }
            if let journalReader {
                journal = try? await journalReader.currentJournal()
            } else {
                journal = nil
            }
        } catch {
            loadError = SettingsTransferErrorText.describe(error)
        }
    }

    static func exportFileName(format: ConfigExportFormat) -> String {
        switch format {
        case .osmiumBundleV1: return "osmium-config-bundle.json"
        case .facetPortableV1: return "facet-portable-settings.json"
        }
    }
}
