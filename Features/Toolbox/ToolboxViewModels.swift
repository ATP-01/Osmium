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
    /// Automatic (page-entry / target-change) load failure, shown
    /// inline only: an alert for work the user never asked for
    /// occludes the page (and UI tests) in the simulator, where a
    /// provider exists but every acquire is refused.
    public private(set) var autoLoadError: String?
    /// Journal probe failure, inline only (entry probe is automatic).
    public private(set) var journalErrorMessage: String?
    public private(set) var isLoadingHistory = false

    private var plannedConfiguration: RestoreConfiguration?
    private var securityScopedSource: URL?
    private var cancellation: AppCancellationToken?
    private var historyCancellation: AppCancellationToken?
    /// Latest history load wins; a target switch invalidates any
    /// in-flight load so stale records never land under a new target.
    private var historyGeneration = 0

    public init(service: AppToolboxService) {
        self.service = service
    }

    /// Gating: only a real authorized provider may create backups or restore private app data.
    public var isAuthorized: Bool { service.hasRootAccessProvider }

    public var requiresAuthorization: Bool { !isAuthorized }

    /// Provider presence is not authorization: access is only verified after
    /// a real authorized operation succeeds (per-root grants may be partial).
    public var authorizationUnverified: Bool { isAuthorized && !hasVerifiedAccess }

    public var hasModifiedConfiguration: Bool {
        // Switching Backup/Restore mode alone is navigation, not
        // a pending write configuration.
        var comparable = draft
        comparable.operation = applied.operation
        return comparable != applied
    }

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

    /// A create-backup write needs a selected target; picking the
    /// instance is the configuration (repeat backups of the same
    /// instance stay possible after one succeeds).
    public var canApplyCreateBackup: Bool {
        guard draft.operation == .createBackup else { return false }
        return targetInstance != nil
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
        historyCancellation?.cancel()
    }

    // MARK: Draft mutation helpers

    public func setOperation(_ operation: WriteOperation) {
        draft.operation = operation
    }

    public func selectTarget(_ instance: AppInstance) {
        guard draft.targetInstanceID != instance.id else { return }
        draft.targetInstanceID = instance.id
        // The previous target's history must not pose as this
        // target's while the new load is in flight (or if it fails).
        backupState = nil
        historyGeneration += 1
        isLoadingHistory = false
        historyCancellation?.cancel()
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
        let targetChanged = draft.targetInstanceID != applied.targetInstanceID
        draft = applied
        if targetChanged {
            backupState = nil
            historyGeneration += 1
            isLoadingHistory = false
            historyCancellation?.cancel()
        }
        plan = nil
        plannedConfiguration = nil
        outcome = nil
        errorMessage = nil
    }

    // MARK: Authorized reads

    public func loadInstances(automatic: Bool = false) async {
        guard !isWorking, !isApplying else { return }
        isWorking = true
        errorMessage = nil
        if !automatic { autoLoadError = nil }
        let token = AppCancellationToken()
        cancellation = token
        defer {
            isWorking = false
            if cancellation === token { cancellation = nil }
        }

        let engine = service
        do {
            try engine.requireRootAccessProvider()
            let snapshot = try await withTaskCancellationHandler {
                try await withSession { active in
                    try await engine.loadCatalog(
                        session: active,
                        discover: true,
                        measureSizes: false,
                        force: true,
                        cancellation: token
                    )
                }
            } onCancel: {
                token.cancel()
            }
            guard !token.isCancelled, !Task.isCancelled else { return }
            instances = snapshot.entries.map(\.instance)
            hasVerifiedAccess = true
            autoLoadError = nil
            if let current = draft.targetInstanceID, !instances.contains(where: { $0.id == current }) {
                draft.targetInstanceID = nil
                backupState = nil
                historyGeneration += 1
                isLoadingHistory = false
                historyCancellation?.cancel()
            }
        } catch {
            apply(error: error, automatic: automatic)
        }
    }

    /// Backup history is a sandbox read (records live in the app's
    /// own backup root): it must never acquire the privileged app
    /// roots, especially not automatically on every target change.
    public func loadBackupHistory(automatic: Bool = false) async {
        guard let instance = targetInstance else { return }
        historyGeneration += 1
        let generation = historyGeneration
        isLoadingHistory = true
        if !automatic {
            errorMessage = nil
            autoLoadError = nil
        }
        let token = AppCancellationToken()
        historyCancellation?.cancel()
        historyCancellation = token
        defer {
            if generation == historyGeneration {
                isLoadingHistory = false
            }
            if historyCancellation === token { historyCancellation = nil }
        }

        let engine = service
        // Measuring the backup tree is file IO; keep it off the
        // main actor. The token interrupts the walk between
        // records; generation checks discard any late result.
        let read = Task.detached(priority: .userInitiated) {
            try engine.backupHistory(
                instance: instance, cancellation: token)
        }
        do {
            let state = try await withTaskCancellationHandler {
                try await read.value
            } onCancel: {
                token.cancel()
                read.cancel()
            }
            guard generation == historyGeneration,
                  draft.targetInstanceID == instance.id,
                  !token.isCancelled, !Task.isCancelled
            else { return }
            backupState = state
            autoLoadError = nil
        } catch {
            guard generation == historyGeneration,
                  draft.targetInstanceID == instance.id
            else { return }
            apply(error: error, automatic: automatic)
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

        // Group selection / tolerate-changing-source have no UI
        // in the simplified page: pin them to the visible
        // defaults (all groups, strict source) instead of
        // letting invisible draft state widen the restore.
        draft.selectedGroups = []
        draft.tolerateChangingSource = false
        let configuration = currentRestoreConfiguration
        let requestedGroups: [String]? = nil

        let engine = service
        let planRequest = AppRestorePlanRequest(
            backupURL: source,
            descriptorIndex: draft.descriptorIndex,
            target: instance,
            mergeSemantics: draft.mergeSemantics,
            includeGroups: requestedGroups,
            keepSafetyBackupAfterSuccess: draft.keepSafetyBackupAfterSuccess,
            tolerateChangingSource: false,
            computeDiff: true
        )
        do {
            try engine.requireRootAccessProvider()
            let produced = try await withTaskCancellationHandler {
                try await withSession { active in
                    try await engine.planRestore(
                        session: active,
                        request: planRequest,
                        cancellation: token
                    )
                }
            } onCancel: {
                token.cancel()
            }
            plan = produced
            plannedConfiguration = configuration
            // A plan is a preview, never a success.
            // Groups have no picker any more and nil means ALL:
            // name them in the plan outcome so the scope the
            // user approves is the scope that gets written.
            let groupScope = produced.groupsToRestore.isEmpty
                ? NSLocalizedString("backup.groups.none", comment: "")
                : NSLocalizedString("backup.plan.groups", comment: "")
                    + ": " + produced.groupsToRestore.joined(separator: ", ")
            outcome = .info(
                String(
                    format: NSLocalizedString("backup.result.planned_format", comment: ""),
                    produced.partsToRestore.joined(separator: ", "),
                    produced.partsToPurge.isEmpty
                        ? NSLocalizedString("backup.plan.no_purge", comment: "")
                        : produced.partsToPurge.joined(separator: ", ")
                ) + "\n" + groupScope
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
        // No UI toggles this any more; strict source only.
        draft.tolerateChangingSource = false
        let tolerate = false
        do {
            try engine.requireRootAccessProvider()
            let token = cancellation
            let receipt = try await withTaskCancellationHandler {
                try await withSession { active in
                    try await engine.createBackup(
                        session: active,
                        instance: instance,
                        reason: nil,
                        note: note,
                        tolerateChangingSource: tolerate,
                        cancellation: token
                    )
                }
            } onCancel: {
                token?.cancel()
            }
            lastBackupReceipt = receipt
            // History is a sandbox read: never hold the lease
            // for its tree walk, and a failed reread must not
            // wipe the history already on screen (the backup
            // itself is verified either way).
            if draft.targetInstanceID == instance.id {
                await refreshHistoryAfterWrite(
                    instance: instance, token: token)
            }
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
            let receipt = try await withTaskCancellationHandler {
                try await withSession { active in
                    try await engine.executeRestore(
                        session: active,
                        plan: plan,
                        descriptorIndex: descriptorIndex,
                        cancellation: token
                    )
                }
            } onCancel: {
                token?.cancel()
            }
            lastRestoreReceipt = receipt

            if receipt.isFullyVerified {
                applied = draft
                self.plan = nil
                plannedConfiguration = nil
                if draft.targetInstanceID == plan.target.id {
                    await refreshHistoryAfterWrite(
                        instance: plan.target, token: token)
                }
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

    /// Sandbox history reread after a verified write: off the
    /// main actor, outside any lease, and a failure keeps the
    /// history already on screen instead of wiping it.
    private func refreshHistoryAfterWrite(
        instance: AppInstance, token: AppCancellationToken?
    ) async {
        let generation = historyGeneration
        let engine = service
        let state = try? await Task.detached(
            priority: .userInitiated
        ) {
            try engine.backupHistory(
                instance: instance, cancellation: token)
        }.value
        // A target switch / newer history load during the walk
        // owns the page now; this reread must not land under it.
        if let state, generation == historyGeneration,
           draft.targetInstanceID == instance.id {
            backupState = state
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
            do {
                hasActiveJournal = try await service.hasActiveRestoreJournal()
                journalErrorMessage = nil
            } catch {
                // The recovery itself ran; a failed journal reread
                // must not be swallowed into a fake "no journal".
                journalErrorMessage = AppEngineMessage.text(error)
            }
        } catch {
            apply(error: error)
        }
    }

    /// Read-only journal probe; no authorized roots required. A
    /// read failure is surfaced inline, never as "no journal".
    public func refreshJournalState() async {
        do {
            hasActiveJournal = try await service.hasActiveRestoreJournal()
            journalErrorMessage = nil
        } catch {
            journalErrorMessage = AppEngineMessage.text(error)
        }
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

    private func apply(
        error: Error, asFailure: Bool = false, automatic: Bool = false
    ) {
        let message = AppEngineMessage.text(error)
        if error is CancellationError
            || (error as? AppEngineError) == .cancelled {
            if automatic { return }
            // User-cancelled is not a failure: outcome row only, no
            // errorMessage (which would also fire the failure popup).
            errorMessage = nil
            outcome = .cancelled
            return
        }
        if automatic {
            // Inline only: no errorMessage/outcome, so no alert
            // fires for work the user never requested.
            autoLoadError = message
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
    /// Automatic entry-scan failure, inline only (no alert for
    /// work the user never requested; simulator acquires refuse).
    public private(set) var autoLoadError: String?

    private var scannedConfiguration: ScanConfiguration?
    /// Route the current report was acquired through. A route
    /// switch makes the live report stale: sizes/verdicts from
    /// the old backend must not drive a clean under the new one.
    private var reportRoute: AccessRoute?
    private var cancellation: AppCancellationToken?

    /// Process-wide scan cache (WQFiles-style): re-entering the page
    /// within five minutes shows the last report instead of walking
    /// every container again. Keyed by route: switching route and
    /// back replays each route's own verdicts, never the other's.
    private struct CachedScan {
        var report: CacheScanReport
        var configuration: ScanConfiguration
        var scannedAt: Date
        var crashLogAvailability: CrashLogAvailability
        /// The user's own selection: re-entry must not re-check
        /// entries they deliberately deselected.
        var selectedEntryIDs: Set<String>
    }
    private struct CacheKey: Hashable {
        var route: AccessRoute
        var serviceID: ObjectIdentifier
    }
    private static var cachedScans: [CacheKey: CachedScan] = [:]

    private var cacheKey: CacheKey {
        cacheKey(route: SystemAccessRouteStore.shared.route)
    }

    private func cacheKey(route: AccessRoute) -> CacheKey {
        CacheKey(route: route, serviceID: ObjectIdentifier(service))
    }
    static let cacheLifetime: TimeInterval = 300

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
        if reportRoute != SystemAccessRouteStore.shared.route {
            return true
        }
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
        syncCachedSelection()
    }

    public func selectAllSelectable() {
        draft.selectedEntryIDs = Set(selectableEntries.map(\.id))
        syncCachedSelection()
    }

    public func clearSelection() {
        draft.selectedEntryIDs = []
        syncCachedSelection()
    }

    /// Keep the process cache's selection in step with the page,
    /// so leaving and re-entering within the TTL restores the
    /// user's deselections instead of the defaults.
    private func syncCachedSelection() {
        guard reportRoute == SystemAccessRouteStore.shared.route
        else { return }
        Self.cachedScans[cacheKey]?.selectedEntryIDs =
            draft.selectedEntryIDs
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
        syncCachedSelection()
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

    /// Entry point on page appear: restore a fresh (<5 min) cached
    /// report, otherwise auto-scan once. Never scans without a
    /// provider — the authorization row explains instead.
    public func scanIfNeeded() async {
        // Route switch cancels the old .task and starts this one
        // while the old scan still unwinds: wait for it instead
        // of returning into a stale report nobody rescans.
        while isScanning || isApplying {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if Task.isCancelled { return }
        // Authorization first: a cached report must never replay
        // (or claim verified access) once the provider is gone.
        guard isAuthorized else {
            // Drop only this service's entries: other services'
            // caches are not this page's to wipe.
            Self.cachedScans = Self.cachedScans.filter {
                $0.key.serviceID != ObjectIdentifier(service)
            }
            hasVerifiedAccess = false
            return
        }
        if report != nil {
            // Live report from another route: drop it and rescan
            // under the current backend instead of showing stale
            // sizes as current truth.
            guard reportRoute != SystemAccessRouteStore.shared.route
            else { return }
            report = nil
            scannedConfiguration = nil
            reportRoute = nil
            draft.selectedEntryIDs = []
        }
        if let cached = Self.cachedScans[cacheKey],
           !cached.report.cancelled,
           Date().timeIntervalSince(cached.scannedAt) < Self.cacheLifetime {
            report = cached.report
            reportRoute = SystemAccessRouteStore.shared.route
            scannedConfiguration = cached.configuration
            crashLogAvailability = cached.crashLogAvailability
            draft.includeCrashLogs = cached.configuration.includeCrashLogs
            draft.minimumDisplayBytes = cached.configuration.minimumDisplayBytes
            draft.excludedBundleIDs = cached.configuration.excludedBundleIDs
            draft.excludedInstanceIDs = cached.configuration.excludedInstanceIDs
            let selectable = cached.report.entries.filter { !$0.excluded && !$0.limited }
            draft.selectedEntryIDs = cached.selectedEntryIDs
                .intersection(Set(selectable.map(\.id)))
            // Cache replay is not a fresh verification: access
            // stays unverified until a real acquire succeeds.
            hasVerifiedAccess = false
            return
        }
        await scan(automatic: true)
    }

    /// Real cache scan. Requires an authorized root provider. Read-only.
    /// One serialized session per scan; the engine walks containers
    /// under child leases, never a daemon acquire per container.
    public func scan(automatic: Bool = false) async {
        guard !isScanning, !isApplying else { return }
        isScanning = true
        errorMessage = nil
        outcome = nil
        if !automatic { autoLoadError = nil }
        let token = AppCancellationToken()
        cancellation = token
        defer {
            isScanning = false
            if cancellation === token { cancellation = nil }
        }

        var configuration = currentScanConfiguration
        // Capture the route now: a Settings route switch during
        // the walk must not re-stamp this report under the new
        // backend (it becomes stale instead).
        let scanRoute = SystemAccessRouteStore.shared.route

        let engine = service
        let request = scanRequest()
        do {
            try engine.requireRootAccessProvider()
            let (result, crashLogPaths, crashLogReason) =
                try await withTaskCancellationHandler {
                    try await withSession { active in
                        let outcome = try await engine.scanCaches(
                            session: active,
                            request: request,
                            cancellation: token
                        )
                        return (outcome, active.grant.crashLogPaths, active.grant.crashLogUnavailableReason)
                    }
                } onCancel: {
                    token.cancel()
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
            reportRoute = scanRoute
            hasVerifiedAccess = true
            // A cancelled (partial) report is stale by definition:
            // it must never drive a clean.
            scannedConfiguration = result.report.cancelled
                ? nil : configuration
            if result.report.cancelled {
                Self.cachedScans[cacheKey(route: scanRoute)] = nil
            } else {
                Self.cachedScans[cacheKey(route: scanRoute)] = CachedScan(
                    report: result.report,
                    configuration: configuration,
                    scannedAt: result.report.scannedAt ?? Date(),
                    crashLogAvailability: crashLogAvailability,
                    selectedEntryIDs: draft.selectedEntryIDs
                )
            }
            autoLoadError = nil

            let selectable = result.report.entries.filter { !$0.excluded && !$0.limited }
            var ids = draft.selectedEntryIDs.intersection(Set(selectable.map(\.id)))
            if ids.isEmpty {
                ids = Set(selectable.filter(\.selectedByDefault).map(\.id))
            }
            draft.selectedEntryIDs = ids
            syncCachedSelection()

            if result.report.cancelled {
                outcome = .cancelled
            } else if request.includeCrashLogs, crashLogPaths.isEmpty {
                let reason = crashLogReason
                    ?? NSLocalizedString("cleaner.crash_logs.unavailable", comment: "")
                if automatic {
                    // Inline only; a partial-outcome alert for an
                    // entry scan occludes the page.
                    autoLoadError = reason
                } else {
                    outcome = .partial(reason)
                }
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
            // A failed scan invalidates any older cached report:
            // replaying it would resurrect pre-failure truth.
            Self.cachedScans[cacheKey(route: scanRoute)] = nil
            // Acquire just failed: the live report must not
            // drive a clean on pre-failure sizes.
            scannedConfiguration = nil
            apply(error: error, automatic: automatic)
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
        guard !entriesToClean.isEmpty else {
            isApplying = false
            return
        }

        let engine = service
        let request = scanRequest()
        let scannedAt = report?.scannedAt
        let previousReport = report
        let cleanRoute = SystemAccessRouteStore.shared.route
        let configurationBeforeClean = currentScanConfiguration
        // Rescan only what was cleaned: deselected containers
        // keep their scanned entries instead of being re-walked.
        let rescanRequest = AppCacheScanRequest(
            customTargets: [],
            includeCrashLogs: request.includeCrashLogs
                && entriesToClean.contains { $0.id == "crash-logs" },
            exclusions: request.exclusions,
            minimumDisplayBytes: request.minimumDisplayBytes,
            // nil-instance entries (crash logs/custom) have no
            // instance to scope to: an empty set would rescan
            // nothing and keep pre-clean sizes as truth.
            onlyInstanceIDs: entriesToClean.contains {
                $0.instanceID == nil && $0.id != "crash-logs"
            } ? nil : Set(entriesToClean.compactMap(\.instanceID))
        )
        do {
            try engine.requireRootAccessProvider()
            let (cleanOutcome, crashLogPaths, crashLogReason) =
                try await withTaskCancellationHandler {
                    try await withSession { active in
                        let outcome = try await engine.cleanCaches(
                            session: active,
                            request: AppCacheCleanRequest(
                                entries: entriesToClean,
                                exclusions: request.exclusions,
                                customTargets: [],
                                scannedAt: scannedAt
                            ),
                            rescan: rescanRequest,
                            cancellation: token
                        )
                        return (outcome, active.grant.crashLogPaths, active.grant.crashLogUnavailableReason)
                    }
                } onCancel: {
                    token.cancel()
                }
            applyCrashLogGrant(paths: crashLogPaths, reason: crashLogReason)
            hasVerifiedAccess = true
            lastCleanResult = cleanOutcome.result
            let merged = Self.mergedReport(
                previous: previousReport,
                cleanedEntryIDs: Set(entriesToClean.map(\.id)),
                rescan: cleanOutcome.rescan)
            report = merged
            reportRoute = cleanRoute
            let rescanCancelled = cleanOutcome.rescan.cancelled
            // A cancelled rescan leaves merged sizes unverified:
            // stale, never clean-driving, never verified.
            // Otherwise stamp the configuration the merged report
            // really reflects (a deselected crash-log entry kept
            // from the previous scan keeps includeCrashLogs true
            // even if this session's grant dropped the paths).
            if rescanCancelled {
                scannedConfiguration = nil
            } else if merged.entries.contains(where: { $0.id == "crash-logs" }),
                      configurationBeforeClean.includeCrashLogs {
                scannedConfiguration = configurationBeforeClean
            } else {
                scannedConfiguration = currentScanConfiguration
            }

            let cleaned = Set(cleanOutcome.result.cleanedEntryIDs)
            let surviving = Set(merged.entries.map(\.id))
            draft.selectedEntryIDs = draft.selectedEntryIDs
                .subtracting(cleaned)
                .intersection(surviving)

            if cleanOutcome.result.cancelled || rescanCancelled {
                Self.cachedScans[cacheKey(route: cleanRoute)] = nil
            } else {
                // Cache the merged report with the pruned
                // selection; TTL stays anchored to the original
                // scan so cleaning one container cannot keep
                // deselected sizes "fresh" forever.
                Self.cachedScans[cacheKey(route: cleanRoute)] = CachedScan(
                    report: merged,
                    configuration: scannedConfiguration
                        ?? currentScanConfiguration,
                    scannedAt: merged.scannedAt ?? Date(),
                    crashLogAvailability: crashLogAvailability,
                    selectedEntryIDs: draft.selectedEntryIDs
                )
            }

            if cleanOutcome.result.cancelled || rescanCancelled {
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
            // Clean failed (possibly mid-delete): pre-clean sizes
            // may no longer be true. Drop the cache and mark the
            // live report stale so it cannot drive another clean
            // until a rescan re-measures.
            Self.cachedScans[cacheKey(route: cleanRoute)] = nil
            scannedConfiguration = nil
            apply(error: error, asFailure: true)
        }
    }

    private func apply(
        error: Error, asFailure: Bool = false, automatic: Bool = false
    ) {
        let message = AppEngineMessage.text(error)
        if error is CancellationError
            || (error as? AppEngineError) == .cancelled {
            if automatic { return }
            // User-cancelled is not a failure: outcome row only, no
            // errorMessage (which would also fire the failure popup).
            errorMessage = nil
            outcome = .cancelled
            return
        }
        if automatic {
            autoLoadError = message
            return
        }
        errorMessage = message
        if asFailure {
            outcome = .failure(message)
        }
    }

    /// Fresh entries for cleaned containers + untouched entries
    /// for everything deselected. scannedAt stays the original
    /// scan's: deselected entries are that old, and the clean
    /// guard (skip items modified after scannedAt) must not
    /// silently widen.
    static func mergedReport(
        previous: CacheScanReport?,
        cleanedEntryIDs: Set<String>,
        rescan: CacheScanReport
    ) -> CacheScanReport {
        guard let previous else { return rescan }
        // Keep previous entries the rescan did not replace
        // (deselected, or un-reached by a cancelled rescan);
        // rescan entries win on ID, never duplicates.
        let rescannedIDs = Set(rescan.entries.map(\.id))
        let kept = previous.entries.filter {
            !rescannedIDs.contains($0.id)
                && (!cleanedEntryIDs.contains($0.id) || rescan.cancelled)
        }
        var entries = kept + rescan.entries
        entries.sort {
            if $0.totalAllocatedBytes != $1.totalAllocatedBytes {
                return $0.totalAllocatedBytes > $1.totalAllocatedBytes
            }
            return $0.totalLogicalBytes > $1.totalLogicalBytes
        }
        let reclaimable = entries.filter { !$0.excluded && !$0.limited }
        return CacheScanReport(
            entries: entries,
            checkedContainers: previous.checkedContainers,
            limitedContainers: entries.filter(\.limited).count,
            excludedCount: entries.filter(\.excluded).count,
            totalReclaimableLogicalBytes: reclaimable.reduce(UInt64(0)) {
                $0 &+ $1.totalLogicalBytes
            },
            totalReclaimableAllocatedBytes: reclaimable.reduce(UInt64(0)) {
                $0 &+ $1.totalAllocatedBytes
            },
            totalHardLinkDuplicatesSkipped:
                previous.totalHardLinkDuplicatesSkipped,
            completed: previous.completed && rescan.completed,
            cancelled: rescan.cancelled,
            notes: (previous.notes + rescan.notes).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } },
            scannedAt: previous.scannedAt
        )
    }

    /// Acquires a fresh grant for one operation and always releases it, so a revoked grant
    /// cannot keep mutating containers through a stale cached session.
    private func withSession<T>(
        _ body: @escaping @Sendable (AppAuthorizedSession) async throws -> T
    ) async throws -> T where T: Sendable {
        try await service.withAuthorizedSession(body)
    }

}
