import Foundation
import Observation

// MARK: - Shared Formatting

enum AppEngineMessage {
    /// Prefers the engine's own localized description (`AppEngineError` / `AppRootAccessError`).
    static func text(_ error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return error.localizedDescription
    }
}

enum AppSizeFormatter {
    static func text(_ bytes: UInt64) -> String {
        ByteFormatter.format(Int64(clamping: bytes))
    }
}

// MARK: - App Directory (read-only)

@MainActor
@Observable
public final class AppDirectoryViewModel {
    public enum SortOption: String, CaseIterable, Identifiable, Sendable {
        case sizeDescending
        case nameAscending
        public var id: String { rawValue }
    }

    public enum SourceFilter: String, CaseIterable, Identifiable, Sendable {
        case all
        case native
        case liveContainer
        public var id: String { rawValue }
    }

    public struct InstanceDetail: Identifiable, Sendable, Hashable {
        public let entry: AppCatalogEntry
        public let identity: ContainerFileIdentity?
        public let identityError: String?
        public let usage: UsageAnalysisReport?
        public let usageError: String?
        public let backupState: AppInstanceBackupState?
        public let historyError: String?

        public var id: String { entry.id }
    }

    private let service: AppToolboxService

    public private(set) var snapshot: AppCatalogSnapshot?
    public private(set) var isScanning = false
    public private(set) var hasVerifiedAccess = false
    public private(set) var errorMessage: String?
    public private(set) var detail: InstanceDetail?
    public private(set) var isLoadingDetail = false

    // View-only state: applies immediately and never touches the device.
    public var searchText: String = ""
    public var sortOption: SortOption = .sizeDescending
    public var sourceFilter: SourceFilter = .all
    public var onlyBackedUp: Bool = false

    private var cancellation: AppCancellationToken?

    public init(service: AppToolboxService) {
        self.service = service
    }

    /// Gating: only a real authorized provider may drive private-container work.
    public var isAuthorized: Bool { service.hasRootAccessProvider }

    public var requiresAuthorization: Bool { !isAuthorized }

    /// Provider presence is not authorization: access is only verified after
    /// a real authorized operation succeeds (per-root grants may be partial).
    public var authorizationUnverified: Bool { isAuthorized && !hasVerifiedAccess }

    public var entries: [AppCatalogEntry] {
        guard let snapshot else { return [] }
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = snapshot.entries.filter { entry in
            switch sourceFilter {
            case .all:
                break
            case .native:
                if entry.instance.origin.isLiveContainer { return false }
            case .liveContainer:
                if !entry.instance.origin.isLiveContainer { return false }
            }
            if onlyBackedUp, !entry.hasBackup { return false }
            guard !trimmed.isEmpty else { return true }
            let instance = entry.instance
            return instance.displayName.lowercased().contains(trimmed)
                || instance.bundleID.lowercased().contains(trimmed)
                || (instance.origin.liveContainerName?.lowercased().contains(trimmed) ?? false)
                || instance.hostID.lowercased().contains(trimmed)
                || instance.instanceID.lowercased().contains(trimmed)
        }

        switch sortOption {
        case .sizeDescending:
            return filtered.sorted { lhs, rhs in
                if lhs.allocatedSizeBytes != rhs.allocatedSizeBytes {
                    return lhs.allocatedSizeBytes > rhs.allocatedSizeBytes
                }
                let order = lhs.instance.displayName.localizedCaseInsensitiveCompare(rhs.instance.displayName)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.id < rhs.id
            }
        case .nameAscending:
            return filtered.sorted { lhs, rhs in
                let order = lhs.instance.displayName.localizedCaseInsensitiveCompare(rhs.instance.displayName)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.id < rhs.id
            }
        }
    }

    public var isPartialScan: Bool {
        guard let snapshot else { return false }
        return !snapshot.complete
    }

    public var nativeCount: Int {
        snapshot?.entries.filter { !$0.instance.origin.isLiveContainer }.count ?? 0
    }

    public var liveContainerCount: Int {
        snapshot?.entries.filter(\.instance.origin.isLiveContainer).count ?? 0
    }

    public func cancelRunningWork() {
        cancellation?.cancel()
    }

    /// Real catalog discovery. Requires an authorized root provider.
    public func scan(measureSizes: Bool) async {
        guard !isScanning, !isLoadingDetail else { return }
        isScanning = true
        errorMessage = nil
        let token = AppCancellationToken()
        cancellation = token
        defer {
            isScanning = false
            cancellation = nil
        }

        let engine = service
        do {
            try engine.requireRootAccessProvider()
            snapshot = try await withSession { active in
                try await engine.loadCatalog(
                    session: active,
                    discover: true,
                    measureSizes: measureSizes,
                    includeExtensions: false,
                    includeGroups: false,
                    force: true,
                    cancellation: token
                )
            }
            hasVerifiedAccess = true
        } catch {
            apply(error: error)
        }
    }

    /// Loads per-instance identity, container usage and backup history. Read-only.
    public func loadDetail(for entry: AppCatalogEntry) async {
        guard !isLoadingDetail, !isScanning else { return }
        isLoadingDetail = true
        errorMessage = nil
        defer { isLoadingDetail = false }

        let engine = service
        do {
            try engine.requireRootAccessProvider()
            let loaded = try await withSession { active -> InstanceDetail in
                var identity: ContainerFileIdentity?
                var identityError: String?
                do {
                    identity = try engine.revalidateInstance(session: active, instance: entry.instance)
                } catch {
                    identityError = AppEngineMessage.text(error)
                }
                var usage: UsageAnalysisReport?
                var usageError: String?
                do {
                    usage = try engine.analyzeContainer(path: entry.instance.dataContainerPath)
                } catch {
                    usageError = AppEngineMessage.text(error)
                }
                var backupState: AppInstanceBackupState?
                var historyError: String?
                do {
                    backupState = try engine.backupHistory(session: active, instance: entry.instance)
                } catch {
                    historyError = AppEngineMessage.text(error)
                }
                return InstanceDetail(
                    entry: entry,
                    identity: identity,
                    identityError: identityError,
                    usage: usage,
                    usageError: usageError,
                    backupState: backupState,
                    historyError: historyError
                )
            }
            detail = loaded
        } catch {
            apply(error: error)
        }
    }

    public func clearDetail() {
        detail = nil
    }

    private func apply(error: Error) {
        // User-cancelled is not a failure; never surface it inline.
        if error is CancellationError
            || (error as? AppEngineError) == .cancelled {
            errorMessage = nil
            return
        }
        errorMessage = AppEngineMessage.text(error)
    }

    /// Acquires a fresh grant for one operation and always releases it, so a revoked grant
    /// cannot keep mutating containers through a stale cached session.
    private func withSession<T>(
        _ body: @escaping @Sendable (AppAuthorizedSession) async throws -> T
    ) async throws -> T where T: Sendable {
        try await service.withAuthorizedSession(body)
    }

}

// MARK: - Data & Backups

@MainActor
@Observable
public final class DataBackupViewModel {
    public enum WriteOperation: String, CaseIterable, Identifiable, Sendable {
        case createBackup
        case restore
        public var id: String { rawValue }
    }

    /// Page-local write configuration. Nothing here reaches the device until `apply()` runs.
    public struct BackupDraft: Sendable, Hashable {
        public var operation: WriteOperation = .createBackup
        public var targetInstanceID: String?
        public var sourceURL: URL?
        public var descriptorIndex: Int = 0
        public var note: String = ""
        public var tolerateChangingSource: Bool = false
        public var mergeSemantics: BackupMergeSemantics = .preserveExtra
        public var keepSafetyBackupAfterSuccess: Bool = true
        public var selectedGroups: Set<String> = []

        public init() {}
    }

    /// Identity of the configuration a reviewed plan was produced from.
    struct RestoreConfiguration: Sendable, Hashable {
        var sourcePath: String
        var descriptorIndex: Int
        var targetID: String
        var mergeSemantics: BackupMergeSemantics
        var keepSafetyBackupAfterSuccess: Bool
        var tolerateChangingSource: Bool
        var selectedGroups: Set<String>
    }

    public enum Outcome: Sendable, Hashable {
        case info(String)
        case verified(String)
        case partial(String)
        case failure(String)
        case cancelled
    }

    private let service: AppToolboxService

    public var draft = BackupDraft()
    private var applied = BackupDraft()

    public private(set) var inspected: [ImportedBackupDescriptor] = []
    public private(set) var staged: AppStagedImportReceipt?
    public private(set) var plan: AppRestorePlan?
    public private(set) var backupState: AppInstanceBackupState?
    public private(set) var recoveryResult: InterruptedRestoreRecoveryResult?
    public private(set) var instances: [AppInstance] = []
    public private(set) var isWorking = false
    public private(set) var isApplying = false
    public private(set) var errorMessage: String?
    public private(set) var outcome: Outcome?
    public private(set) var hasVerifiedAccess = false
    public private(set) var lastBackupReceipt: AppBackupCreationReceipt?
    public private(set) var lastExportReceipt: AppExportArchiveReceipt?
    public private(set) var lastRestoreReceipt: AppRestoreExecutionReceipt?
    public private(set) var hasActiveJournal = false

    private var plannedConfiguration: RestoreConfiguration?
    private var securityScopedSource: URL?
    private var cancellation: AppCancellationToken?

    public init(service: AppToolboxService) {
        self.service = service
    }

    /// Gating: only a real authorized provider may create backups or restore private app data.
    public var isAuthorized: Bool { service.hasRootAccessProvider }

    public var requiresAuthorization: Bool { !isAuthorized }

    /// Provider presence is not authorization: access is only verified after
    /// a real authorized operation succeeds (per-root grants may be partial).
    public var authorizationUnverified: Bool { isAuthorized && !hasVerifiedAccess }

    public var hasModifiedConfiguration: Bool { draft != applied }

    public var targetInstance: AppInstance? {
        guard let id = draft.targetInstanceID else { return nil }
        return instances.first { $0.id == id }
    }

    public var selectedDescriptor: ImportedBackupDescriptor? {
        guard inspected.indices.contains(draft.descriptorIndex) else { return inspected.first }
        return inspected[draft.descriptorIndex]
    }

    public var availableGroups: [String] {
        targetInstance?.appGroupPaths.keys.sorted() ?? []
    }

    /// A reviewed plan is only usable while the configuration it was produced from is unchanged.
    public var planIsCurrent: Bool {
        guard plan != nil, let plannedConfiguration else { return false }
        return plannedConfiguration == currentRestoreConfiguration
    }

    /// A create-backup write needs at least a selected target and a user-visible configuration change.
    public var canApplyCreateBackup: Bool {
        guard draft.operation == .createBackup else { return false }
        return targetInstance != nil && hasModifiedConfiguration
    }

    public var hasPendingWrite: Bool {
        switch draft.operation {
        case .createBackup:
            return canApplyCreateBackup
        case .restore:
            return planIsCurrent
        }
    }

    public var canApply: Bool {
        !isApplying && !isWorking && isAuthorized && hasPendingWrite
    }

    public var canPlan: Bool {
        !isWorking && !isApplying && isAuthorized
            && targetInstance != nil
            && draft.sourceURL != nil
            && inspected.indices.contains(draft.descriptorIndex)
    }

    public func cancelRunningWork() {
        cancellation?.cancel()
    }

    // MARK: Draft mutation helpers

    public func setOperation(_ operation: WriteOperation) {
        draft.operation = operation
    }

    public func selectTarget(_ instance: AppInstance) {
        draft.targetInstanceID = instance.id
    }

    public func selectDescriptor(at index: Int) {
        guard inspected.indices.contains(index) else { return }
        draft.descriptorIndex = index
        staged = nil
    }

    public func toggleGroup(_ groupID: String) {
        if draft.selectedGroups.contains(groupID) {
            draft.selectedGroups.remove(groupID)
        } else {
            draft.selectedGroups.insert(groupID)
        }
    }

    /// Restores the last applied configuration and drops any reviewed plan.
    public func discardDraft() {
        draft = applied
        plan = nil
        plannedConfiguration = nil
        outcome = nil
        errorMessage = nil
    }

    // MARK: Authorized reads

    public func loadInstances() async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        let engine = service
        do {
            try engine.requireRootAccessProvider()
            let snapshot = try await withSession { active in
                try await engine.loadCatalog(
                    session: active,
                    discover: true,
                    measureSizes: false,
                    force: true
                )
            }
            instances = snapshot.entries.map(\.instance)
            hasVerifiedAccess = true
            if let current = draft.targetInstanceID, !instances.contains(where: { $0.id == current }) {
                draft.targetInstanceID = nil
            }
        } catch {
            apply(error: error)
        }
    }

    public func loadBackupHistory() async {
        guard !isWorking else { return }
        guard let instance = targetInstance else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        let engine = service
        do {
            try engine.requireRootAccessProvider()
            backupState = try await withSession { active in
                try engine.backupHistory(session: active, instance: instance)
            }
        } catch {
            apply(error: error)
        }
    }

    // MARK: Offline inspection / staging / export (no private access required)

    public func chooseSource(_ url: URL) async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        outcome = nil
        defer { isWorking = false }

        releaseSourceAccess()
        if url.startAccessingSecurityScopedResource() {
            securityScopedSource = url
        }

        do {
            let descriptors = try service.inspectBackup(at: url)
            guard !descriptors.isEmpty else {
                throw AppEngineError.unsupportedArchiveFormat(
                    "No restorable backup found at \(url.lastPathComponent)"
                )
            }
            inspected = descriptors
            staged = nil
            plan = nil
            plannedConfiguration = nil
            draft.sourceURL = url
            draft.descriptorIndex = 0
        } catch {
            inspected = []
            draft.sourceURL = nil
            errorMessage = AppEngineMessage.text(error)
        }
    }

    public func stageCurrentImport() async {
        guard !isWorking else { return }
        guard let descriptor = selectedDescriptor else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        do {
            let receipt = try service.stageImport(
                descriptor: descriptor,
                targetInstance: targetInstance
            )
            staged = receipt
            // Staging is never a restore success.
            outcome = .info(
                String(
                    format: NSLocalizedString("backup.result.staged_format", comment: ""),
                    receipt.verifiedPartCount,
                    receipt.staged.restoredParts.joined(separator: ", ")
                )
            )
        } catch {
            errorMessage = AppEngineMessage.text(error)
        }
    }

    public func discardStagedImport() {
        guard let staged else { return }
        service.discardStagedImport(staged)
        self.staged = nil
        if case .info = outcome { outcome = nil }
    }

    public func exportStagedArchive(format: ArchiveFormatKind) async {
        guard !isWorking else { return }
        guard let staged else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        do {
            let receipt = try service.exportArchive(
                from: staged.staged.dataPartRootURL,
                format: format,
                suggestedName: staged.descriptor.bundleID
            )
            lastExportReceipt = receipt
            outcome = .verified(
                String(
                    format: NSLocalizedString("backup.result.exported_format", comment: ""),
                    receipt.entryCount,
                    AppSizeFormatter.text(UInt64(max(0, receipt.archiveBytes)))
                )
            )
        } catch {
            errorMessage = AppEngineMessage.text(error)
        }
    }

    // MARK: Restore planning (read + preview)

    public func planRestore() async {
        guard canPlan else { return }
        guard let instance = targetInstance, let source = draft.sourceURL else { return }
        isWorking = true
        errorMessage = nil
        outcome = nil
        let token = AppCancellationToken()
        cancellation = token
        defer {
            isWorking = false
            cancellation = nil
        }

        let configuration = currentRestoreConfiguration
        let requestedGroups = draft.selectedGroups.isEmpty
            ? nil
            : draft.selectedGroups.sorted()

        let engine = service
        let planRequest = AppRestorePlanRequest(
            backupURL: source,
            descriptorIndex: draft.descriptorIndex,
            target: instance,
            mergeSemantics: draft.mergeSemantics,
            includeGroups: requestedGroups,
            keepSafetyBackupAfterSuccess: draft.keepSafetyBackupAfterSuccess,
            tolerateChangingSource: draft.tolerateChangingSource,
            computeDiff: true
        )
        do {
            try engine.requireRootAccessProvider()
            let produced = try await withSession { active in
                try await engine.planRestore(
                    session: active,
                    request: planRequest,
                    cancellation: token
                )
            }
            plan = produced
            plannedConfiguration = configuration
            // A plan is a preview, never a success.
            outcome = .info(
                String(
                    format: NSLocalizedString("backup.result.planned_format", comment: ""),
                    produced.partsToRestore.joined(separator: ", "),
                    produced.partsToPurge.isEmpty
                        ? NSLocalizedString("backup.plan.no_purge", comment: "")
                        : produced.partsToPurge.joined(separator: ", ")
                )
            )
        } catch {
            apply(error: error)
        }
    }

    // MARK: Apply — the only mutation entry point

    public func apply() async {
        guard canApply else { return }
        guard !isApplying else { return }
        isApplying = true
        errorMessage = nil
        outcome = nil
        let token = AppCancellationToken()
        cancellation = token
        defer {
            isApplying = false
            cancellation = nil
        }

        switch draft.operation {
        case .createBackup:
            await performCreateBackup()
        case .restore:
            await performRestore()
        }
    }

    private func performCreateBackup() async {
        guard let instance = targetInstance else { return }
        let engine = service
        let note = AppPathSafety.cleanBackupName(draft.note)
        let tolerate = draft.tolerateChangingSource
        do {
            try engine.requireRootAccessProvider()
            let (receipt, state) = try await withSession { active -> (AppBackupCreationReceipt, AppInstanceBackupState?) in
                let created = try await engine.createBackup(
                    session: active,
                    instance: instance,
                    reason: nil,
                    note: note,
                    tolerateChangingSource: tolerate
                )
                return (created, try? engine.backupHistory(session: active, instance: instance))
            }
            lastBackupReceipt = receipt
            backupState = state
            applied = draft
            outcome = .verified(
                String(
                    format: NSLocalizedString("backup.result.created_format", comment: ""),
                    receipt.backupURL.lastPathComponent,
                    receipt.manifest.parts.joined(separator: ", ")
                )
            )
        } catch {
            apply(error: error, asFailure: true)
        }
    }

    private func performRestore() async {
        guard let plan, planIsCurrent, let descriptorIndex = plannedConfiguration?.descriptorIndex else { return }
        do {
            let engine = service
            try engine.requireRootAccessProvider()
            let token = cancellation
            let (receipt, state) = try await withSession { active -> (AppRestoreExecutionReceipt, AppInstanceBackupState?) in
                let executed = try await engine.executeRestore(
                    session: active,
                    plan: plan,
                    descriptorIndex: descriptorIndex,
                    cancellation: token
                )
                return (executed, try? engine.backupHistory(session: active, instance: plan.target))
            }
            lastRestoreReceipt = receipt

            if receipt.isFullyVerified {
                applied = draft
                self.plan = nil
                plannedConfiguration = nil
                backupState = state
                outcome = .verified(
                    String(
                        format: NSLocalizedString("backup.result.restored_format", comment: ""),
                        receipt.result.restoredParts.joined(separator: ", "),
                        receipt.result.purgedParts.isEmpty
                            ? NSLocalizedString("backup.plan.no_purge", comment: "")
                            : receipt.result.purgedParts.joined(separator: ", ")
                    )
                )
            } else {
                // Partial: keep the draft and the reviewed plan so the user can retry or discard.
                outcome = .partial(
                    String(
                        format: NSLocalizedString("backup.result.partial_format", comment: ""),
                        receipt.verifiedParts.joined(separator: ", "),
                        receipt.mismatchedParts.isEmpty
                            ? receipt.result.restoredParts.joined(separator: ", ")
                            : receipt.mismatchedParts.joined(separator: ", ")
                    )
                )
            }
        } catch {
            apply(error: error, asFailure: true)
        }
    }

    // MARK: Interrupted restore recovery

    public func recoverInterruptedRestore() async {
        guard !isWorking, !isApplying else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        let engine = service
        do {
            try engine.requireRootAccessProvider()
            let result = try await withSession { active in
                try await engine.recoverInterruptedRestore(session: active)
            }
            recoveryResult = result
            hasActiveJournal = try await service.hasActiveRestoreJournal()
        } catch {
            apply(error: error)
        }
    }

    /// Read-only journal probe; no authorized roots required.
    public func refreshJournalState() async {
        hasActiveJournal = (try? await service.hasActiveRestoreJournal()) ?? false
    }

    /// Clears the previous error/outcome when the source picker is
    /// presented, matching the other backup actions: a repeat
    /// identical picker failure then re-alerts instead of being
    /// swallowed as an unchanged value.
    public func beginSourceSelection() {
        errorMessage = nil
        outcome = nil
    }

    /// Surfaces a document-picker failure as a real error instead of a placeholder alert.
    public func setImportFailure(_ message: String) {
        errorMessage = message
        outcome = .failure(message)
    }

    private var currentRestoreConfiguration: RestoreConfiguration? {
        guard let source = draft.sourceURL, let targetID = draft.targetInstanceID else { return nil }
        return RestoreConfiguration(
            sourcePath: source.path,
            descriptorIndex: draft.descriptorIndex,
            targetID: targetID,
            mergeSemantics: draft.mergeSemantics,
            keepSafetyBackupAfterSuccess: draft.keepSafetyBackupAfterSuccess,
            tolerateChangingSource: draft.tolerateChangingSource,
            selectedGroups: draft.selectedGroups
        )
    }

    /// Releases the document-picker security scope. Called when a new source is chosen and when
    /// the page disappears, so a granted URL never leaks access beyond the page's lifetime.
    public func releaseSourceAccess() {
        securityScopedSource?.stopAccessingSecurityScopedResource()
        securityScopedSource = nil
    }

    private func apply(error: Error, asFailure: Bool = false) {
        let message = AppEngineMessage.text(error)
        if error is CancellationError
            || (error as? AppEngineError) == .cancelled {
            // User-cancelled is not a failure: outcome row only, no
            // errorMessage (which would also fire the failure popup).
            errorMessage = nil
            outcome = .cancelled
            return
        }
        errorMessage = message
        if asFailure {
            outcome = .failure(message)
        }
    }

    /// Acquires a fresh grant for one operation and always releases it, so a revoked grant
    /// cannot keep mutating containers through a stale cached session.
    private func withSession<T>(
        _ body: @escaping @Sendable (AppAuthorizedSession) async throws -> T
    ) async throws -> T where T: Sendable {
        try await service.withAuthorizedSession(body)
    }

}

// MARK: - Cleaner

@MainActor
@Observable
public final class CleanerViewModel {
    /// Page-local write configuration. Nothing here deletes anything until `apply()` runs.
    public struct CleanDraft: Sendable, Hashable {
        public var includeCrashLogs: Bool = false
        public var minimumDisplayBytes: UInt64 = 0
        public var excludedBundleIDs: Set<String> = []
        public var excludedInstanceIDs: Set<String> = []
        public var selectedEntryIDs: Set<String> = []

        public init() {}
    }

    /// Identity of the scan configuration a report was produced from.
    struct ScanConfiguration: Sendable, Hashable {
        var includeCrashLogs: Bool
        var minimumDisplayBytes: UInt64
        var excludedBundleIDs: Set<String>
        var excludedInstanceIDs: Set<String>
    }

    public enum Outcome: Sendable, Hashable {
        case info(String)
        case verified(String)
        case partial(String)
        case failure(String)
        case cancelled
    }

    public enum CrashLogAvailability: Sendable, Hashable {
        case unknown
        case available
        case unavailable(String)
    }

    private let service: AppToolboxService

    public var draft = CleanDraft()
    private var applied = CleanDraft()
    public private(set) var crashLogAvailability: CrashLogAvailability = .unknown

    public private(set) var hasVerifiedAccess = false
    public private(set) var report: CacheScanReport?
    public private(set) var lastCleanResult: CacheCleanResult?
    public private(set) var isScanning = false
    public private(set) var isApplying = false
    public private(set) var errorMessage: String?
    public private(set) var outcome: Outcome?

    private var scannedConfiguration: ScanConfiguration?
    private var cancellation: AppCancellationToken?

    public init(service: AppToolboxService) {
        self.service = service
    }

    /// Gating: only a real authorized provider may scan or clean other apps' caches.
    public var isAuthorized: Bool { service.hasRootAccessProvider }

    public var requiresAuthorization: Bool { !isAuthorized }

    /// Provider presence is not authorization: access is only verified after
    /// a real authorized operation succeeds (per-root grants may be partial).
    public var authorizationUnverified: Bool { isAuthorized && !hasVerifiedAccess }

    public var hasModifiedConfiguration: Bool { draft != applied }

    public var entries: [CacheScanEntry] {
        report?.entries ?? []
    }

    public var selectableEntries: [CacheScanEntry] {
        entries.filter { !$0.excluded && !$0.limited }
    }

    public var selectedEntries: [CacheScanEntry] {
        entries.filter { draft.selectedEntryIDs.contains($0.id) }
    }

    /// A report may only drive a deletion while the configuration it was produced from is unchanged.
    public var scanIsStale: Bool {
        guard let scannedConfiguration else { return true }
        return scannedConfiguration != currentScanConfiguration
    }

    /// Dry-run size of the current selection, measured by the scanner (no deletion).
    public var dryRunAllocatedBytes: UInt64 {
        selectedEntries.reduce(UInt64(0)) { $0 &+ $1.totalAllocatedBytes }
    }

    public var dryRunLogicalBytes: UInt64 {
        selectedEntries.reduce(UInt64(0)) { $0 &+ $1.totalLogicalBytes }
    }

    public var knownBundleIDs: [String] {
        Array(Set(entries.compactMap(\.bundleID))).sorted()
    }

    public var hasPendingWrite: Bool {
        report != nil && !scanIsStale && !selectedEntries.isEmpty
    }

    public var canApply: Bool {
        !isApplying && !isScanning && isAuthorized && hasPendingWrite
    }

    public func isSelected(_ entry: CacheScanEntry) -> Bool {
        draft.selectedEntryIDs.contains(entry.id)
    }

    public func isBundleExcluded(_ bundleID: String) -> Bool {
        draft.excludedBundleIDs.contains(bundleID)
    }

    public func toggleSelection(_ entry: CacheScanEntry) {
        guard !entry.excluded, !entry.limited else { return }
        var ids = draft.selectedEntryIDs
        if ids.contains(entry.id) {
            ids.remove(entry.id)
        } else {
            ids.insert(entry.id)
        }
        draft.selectedEntryIDs = ids
    }

    public func selectAllSelectable() {
        draft.selectedEntryIDs = Set(selectableEntries.map(\.id))
    }

    public func clearSelection() {
        draft.selectedEntryIDs = []
    }

    public func toggleExcludedBundle(_ bundleID: String) {
        var excluded = draft.excludedBundleIDs
        if excluded.contains(bundleID) {
            excluded.remove(bundleID)
        } else {
            excluded.insert(bundleID)
        }
        draft.excludedBundleIDs = excluded
    }

    public func discardDraft() {
        draft = applied
        errorMessage = nil
        outcome = nil
    }

    public func cancelRunningWork() {
        cancellation?.cancel()
    }

    private var currentScanConfiguration: ScanConfiguration {
        ScanConfiguration(
            includeCrashLogs: draft.includeCrashLogs,
            minimumDisplayBytes: draft.minimumDisplayBytes,
            excludedBundleIDs: draft.excludedBundleIDs,
            excludedInstanceIDs: draft.excludedInstanceIDs
        )
    }

    private func scanRequest() -> AppCacheScanRequest {
        AppCacheScanRequest(
            customTargets: [],
            includeCrashLogs: draft.includeCrashLogs,
            exclusions: CacheExclusionPolicy(
                excludedBundleIDs: draft.excludedBundleIDs,
                excludedInstanceIDs: draft.excludedInstanceIDs
            ),
            minimumDisplayBytes: draft.minimumDisplayBytes
        )
    }

    /// Probes whether the authorized grant actually covers the crash-log
    /// directory, so the toggle can be disabled with a reason instead of
    /// silently scanning nothing. Acquires and releases one session.
    public func refreshCrashLogAvailability() async {
        if case .available = crashLogAvailability { return }
        guard !isScanning, !isApplying else { return }
        guard isAuthorized else {
            crashLogAvailability = .unavailable(
                NSLocalizedString("cleaner.crash_logs.authorization_required", comment: "")
            )
            draft.includeCrashLogs = false
            return
        }
        let engine = service
        do {
            let grantInfo = try await withSession { active in
                (active.grant.crashLogPaths, active.grant.crashLogUnavailableReason)
            }
            applyCrashLogGrant(paths: grantInfo.0, reason: grantInfo.1)
        } catch {
            // A cancelled probe says nothing about availability;
            // leave the toggle and prior state untouched.
            if !(error is CancellationError) {
                crashLogAvailability = .unavailable(AppEngineMessage.text(error))
                draft.includeCrashLogs = false
            }
        }
    }

    private func applyCrashLogGrant(paths: [String], reason: String?) {
        if paths.isEmpty {
            crashLogAvailability = .unavailable(
                reason ?? NSLocalizedString("cleaner.crash_logs.unavailable", comment: "")
            )
            draft.includeCrashLogs = false
        } else {
            crashLogAvailability = .available
        }
    }

    /// Real cache scan. Requires an authorized root provider. Read-only.
    public func scan() async {
        guard !isScanning, !isApplying else { return }
        isScanning = true
        errorMessage = nil
        outcome = nil
        let token = AppCancellationToken()
        cancellation = token
        defer {
            isScanning = false
            cancellation = nil
        }

        var configuration = currentScanConfiguration

        let engine = service
        let request = scanRequest()
        do {
            try engine.requireRootAccessProvider()
            let (result, crashLogPaths, crashLogReason) = try await withSession { active in
                let outcome = try await engine.scanCaches(
                    session: active,
                    request: request,
                    cancellation: token
                )
                return (outcome, active.grant.crashLogPaths, active.grant.crashLogUnavailableReason)
            }
            applyCrashLogGrant(paths: crashLogPaths, reason: crashLogReason)
            if crashLogPaths.isEmpty, configuration.includeCrashLogs {
                // The report really was produced without crash logs; record
                // that so it stays usable for the app-cache entries.
                configuration = ScanConfiguration(
                    includeCrashLogs: false,
                    minimumDisplayBytes: configuration.minimumDisplayBytes,
                    excludedBundleIDs: configuration.excludedBundleIDs,
                    excludedInstanceIDs: configuration.excludedInstanceIDs
                )
            }
            report = result.report
            hasVerifiedAccess = true
            scannedConfiguration = configuration

            let selectable = result.report.entries.filter { !$0.excluded && !$0.limited }
            var ids = draft.selectedEntryIDs.intersection(Set(selectable.map(\.id)))
            if ids.isEmpty {
                ids = Set(selectable.filter(\.selectedByDefault).map(\.id))
            }
            draft.selectedEntryIDs = ids

            if request.includeCrashLogs, crashLogPaths.isEmpty {
                outcome = .partial(
                    crashLogReason
                        ?? NSLocalizedString("cleaner.crash_logs.unavailable", comment: "")
                )
            } else {
                outcome = .info(
                    String(
                        format: NSLocalizedString("cleaner.result.scanned_format", comment: ""),
                        result.report.entries.count,
                        AppSizeFormatter.text(result.report.totalReclaimableAllocatedBytes)
                    )
                )
            }
        } catch {
            apply(error: error)
        }
    }

    /// The only entry point that deletes anything. Success is reported only from the post-clean rescan.
    public func apply() async {
        guard canApply else { return }
        guard !isApplying else { return }
        isApplying = true
        errorMessage = nil
        outcome = nil
        let token = AppCancellationToken()
        cancellation = token
        defer {
            isApplying = false
            cancellation = nil
        }

        let entriesToClean = selectedEntries
        guard !entriesToClean.isEmpty else { return }

        let engine = service
        let request = scanRequest()
        let scannedAt = report?.scannedAt
        do {
            try engine.requireRootAccessProvider()
            let cleanOutcome = try await withSession { active in
                try await engine.cleanCaches(
                    session: active,
                    request: AppCacheCleanRequest(
                        entries: entriesToClean,
                        exclusions: request.exclusions,
                        customTargets: [],
                        scannedAt: scannedAt
                    ),
                    rescan: request,
                    cancellation: token
                )
            }
            lastCleanResult = cleanOutcome.result
            report = cleanOutcome.rescan
            scannedConfiguration = currentScanConfiguration

            let cleaned = Set(cleanOutcome.result.cleanedEntryIDs)
            let surviving = Set(cleanOutcome.rescan.entries.map(\.id))
            draft.selectedEntryIDs = draft.selectedEntryIDs
                .subtracting(cleaned)
                .intersection(surviving)

            if cleanOutcome.result.cancelled {
                outcome = .cancelled
            } else if cleanOutcome.isFullyCleaned {
                applied = draft
                outcome = .verified(
                    String(
                        format: NSLocalizedString("cleaner.result.cleaned_format", comment: ""),
                        cleanOutcome.result.deletedItemCount,
                        AppSizeFormatter.text(cleanOutcome.result.deletedAllocatedBytes)
                    )
                )
            } else {
                // Partial: keep the surviving selection so the user can retry or discard.
                let failedCount = cleanOutcome.result.failures.count
                    + cleanOutcome.result.skippedInvalidIDs.count
                    + cleanOutcome.result.skippedExcludedIDs.count
                outcome = .partial(
                    String(
                        format: NSLocalizedString("cleaner.result.partial_format", comment: ""),
                        cleanOutcome.result.cleanedEntryIDs.count,
                        failedCount,
                        cleanOutcome.result.failures.first?.reason
                            ?? NSLocalizedString("cleaner.result.no_detail", comment: "")
                    )
                )
            }
        } catch {
            apply(error: error, asFailure: true)
        }
    }

    private func apply(error: Error, asFailure: Bool = false) {
        let message = AppEngineMessage.text(error)
        if error is CancellationError
            || (error as? AppEngineError) == .cancelled {
            // User-cancelled is not a failure: outcome row only, no
            // errorMessage (which would also fire the failure popup).
            errorMessage = nil
            outcome = .cancelled
            return
        }
        errorMessage = message
        if asFailure {
            outcome = .failure(message)
        }
    }

    /// Acquires a fresh grant for one operation and always releases it, so a revoked grant
    /// cannot keep mutating containers through a stale cached session.
    private func withSession<T>(
        _ body: @escaping @Sendable (AppAuthorizedSession) async throws -> T
    ) async throws -> T where T: Sendable {
        try await service.withAuthorizedSession(body)
    }

}
