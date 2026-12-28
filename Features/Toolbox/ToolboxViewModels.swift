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

    /// Instance IDs embed bundle/path case (stage 43): a
    /// reload spelling the same container differently is
    /// the same target, not a lost selection / dropped
    /// history landing.
    private func isCurrentTarget(_ instanceID: String) -> Bool {
        draft.targetInstanceID?.lowercased()
            == instanceID.lowercased()
    }

    public var targetInstance: AppInstance? {
        guard let id = draft.targetInstanceID else { return nil }
        return instances.first {
            $0.id.lowercased() == id.lowercased()
        }
    }

    public var selectedDescriptor: ImportedBackupDescriptor? {
        // Stage 55: a stale index (draft restored over a
        // new source with fewer descriptors) staged and
        // displayed the first descriptor while canPlan
        // already refused the same index — the staged
        // backup was one nobody selected. No selection is
        // nil, never a guessed first.
        guard inspected.indices.contains(draft.descriptorIndex) else { return nil }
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
        guard !isCurrentTarget(instance.id) else { return }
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
        // Stage 59: the descriptor's declared default
        // merge semantics is the picker's starting point
        // (see chooseSource).
        draft.mergeSemantics =
            inspected[index].defaultMergeSemantics
        // Stage 43: dropping the receipt without discarding
        // orphaned its staging tree.
        if let staged { service.discardStagedImport(staged) }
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
        let targetChanged = draft.targetInstanceID?.lowercased()
            != applied.targetInstanceID?.lowercased()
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
            // Stage 39: an incomplete enumeration (unreadable
            // containers, unchecked guests, truncation) is a
            // partial list, not the whole catalog — say so
            // instead of presenting it as complete.
            if !snapshot.complete {
                // Automatic loads report inline only (stage
                // 40): errorMessage fires the failure alert
                // for work the user never requested.
                if automatic {
                    autoLoadError = String(
                        localized: "apps.partial_scan")
                } else {
                    errorMessage = String(
                        localized: "apps.partial_scan")
                }
            }
            if let current = draft.targetInstanceID,
               !instances.contains(where: {
                   $0.id.lowercased() == current.lowercased()
               }) {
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
                  isCurrentTarget(instance.id),
                  !token.isCancelled, !Task.isCancelled
            else { return }
            backupState = state
            autoLoadError = nil
        } catch {
            guard generation == historyGeneration,
                  isCurrentTarget(instance.id)
            else { return }
            apply(error: error, automatic: automatic)
        }
    }

    // MARK: Offline inspection / staging / export (no private access required)

    public func chooseSource(_ url: URL) async {
        guard !isWorking, !isApplying else { return }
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
            if let staged { service.discardStagedImport(staged) }
            staged = nil
            plan = nil
            plannedConfiguration = nil
            draft.sourceURL = url
            draft.descriptorIndex = 0
            // Stage 59: start the merge picker at the
            // descriptor's declared default. It always
            // started at preserveExtra, so a native or
            // declared-complete backup's exact-restore
            // default (purge absent parts) never applied
            // in the UI unless the user re-picked it,
            // while Shortcuts honored it.
            draft.mergeSemantics =
                descriptors[0].defaultMergeSemantics
        } catch {
            // Stage 44: a failed pick must not leave the
            // previous source's staged tree / reviewed plan
            // live — Export stayed enabled and exported the
            // old backup under a failed selection. The new
            // security scope is released with it.
            inspected = []
            if let staged { service.discardStagedImport(staged) }
            staged = nil
            plan = nil
            plannedConfiguration = nil
            draft.sourceURL = nil
            draft.descriptorIndex = 0
            releaseSourceAccess()
            errorMessage = AppEngineMessage.text(error)
        }
    }

    public func stageCurrentImport() async {
        guard !isWorking, !isApplying else { return }
        guard let descriptor = selectedDescriptor else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        // Re-staging replaces the old staged tree; discard it
        // instead of orphaning it (stage 43).
        if let staged { service.discardStagedImport(staged) }
        staged = nil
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
        guard !isApplying, let staged else { return }
        service.discardStagedImport(staged)
        self.staged = nil
        if case .info = outcome { outcome = nil }
    }

    public func exportStagedArchive(format: ArchiveFormatKind) async {
        guard !isWorking, !isApplying else { return }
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
            let exported = String(
                format: NSLocalizedString("backup.result.exported_format", comment: ""),
                receipt.entryCount,
                AppSizeFormatter.text(UInt64(max(0, receipt.archiveBytes)))
            )
            // Stage 45: the archive carries the data root
            // only; staged App Groups are not in it. A
            // verified verdict over a backup with groups
            // claimed a complete export that silently
            // dropped them. Stage 46: declared groups that
            // never staged (invalid/missing group archive)
            // and entries skipped during import are
            // omitted too — neither may ride a verified
            // verdict.
            let stagedGroupFolded = Set(
                staged.staged.groupStagingRoots.keys
                    .map { $0.lowercased() })
            var omittedGroups = Set(
                staged.staged.groupStagingRoots.keys)
            for groupID in staged.descriptor.groups
            where !stagedGroupFolded.contains(
                groupID.lowercased()) {
                omittedGroups.insert(groupID)
            }
            var notes: [String] = []
            if !omittedGroups.isEmpty {
                notes.append(String(
                    format: NSLocalizedString(
                        "backup.result.exported_groups_omitted_format",
                        comment: ""),
                    omittedGroups.sorted().joined(
                        separator: ", ")))
            }
            // Stage 47: declared parts that never staged,
            // entries the importer ignored, and keychain
            // items are omitted from the data-root archive
            // too — the same silent-drop shape as groups.
            let missingParts = staged.descriptor.parts.filter {
                !staged.staged.restoredParts.contains($0)
            }
            if !missingParts.isEmpty {
                notes.append(String(
                    format: NSLocalizedString(
                        "backup.result.exported_parts_omitted_format",
                        comment: ""),
                    missingParts.sorted().joined(
                        separator: ", ")))
            }
            if !staged.descriptor.ignoredEntries.isEmpty {
                notes.append(String(
                    format: NSLocalizedString(
                        "backup.result.exported_ignored_format",
                        comment: ""),
                    staged.descriptor.ignoredEntries.sorted()
                        .joined(separator: ", ")))
            }
            if staged.descriptor.hasKeychain {
                notes.append(NSLocalizedString(
                    "backup.result.exported_keychain_omitted",
                    comment: ""))
            }
            // Stage 60: staged warnings (entries pruned
            // outside the descriptor scope at staging)
            // are omitted from the archive too; the
            // keychain warning already has its own note.
            for warning in staged.staged.warnings
            where !warning.hasPrefix(
                "Keychain items are not restored") {
                notes.append(warning)
            }
            if staged.staged.skippedSymlinks > 0 {
                notes.append(String(
                    format: NSLocalizedString(
                        "backup.result.exported_skipped_format",
                        comment: ""),
                    staged.staged.skippedSymlinks))
            }
            if notes.isEmpty {
                outcome = .verified(exported)
            } else {
                outcome = .partial(
                    exported + "\n"
                        + notes.joined(separator: "\n"))
            }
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
            var groupScope = produced.groupsToRestore.isEmpty
                ? NSLocalizedString("backup.groups.none", comment: "")
                : NSLocalizedString("backup.plan.groups", comment: "")
                    + ": " + produced.groupsToRestore.joined(separator: ", ")
            if !produced.droppedGroups.isEmpty {
                groupScope += "\n"
                    + NSLocalizedString(
                        "backup.plan.groups_dropped", comment: "")
                    + ": "
                    + produced.droppedGroups.joined(
                        separator: ", ")
            }
            outcome = .info(
                String(
                    format: NSLocalizedString("backup.result.planned_format", comment: ""),
                    produced.partsToRestore.joined(separator: ", "),
                    produced.partsToPurge.isEmpty
                        ? NSLocalizedString("backup.plan.no_purge", comment: "")
                        : produced.partsToPurge.joined(separator: ", ")
                ) + "\n" + groupScope
                // Plan warnings render once, in the plan
                // section (stage 61: the outcome banner
                // repeated them on the same screen).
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
        // Stage 48: draft bindings stay live during apply;
        // applied must record the configuration that ran,
        // not whatever the draft became mid-flight.
        let engine = service
        let note = AppPathSafety.cleanBackupName(draft.note)
        // No UI toggles this any more; strict source only.
        draft.tolerateChangingSource = false
        // Capture after the strict-source reset: applied must
        // record the configuration that ran, or a draft that
        // had tolerate on reads modified forever after apply.
        let appliedDraft = draft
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
            if isCurrentTarget(instance.id) {
                await refreshHistoryAfterWrite(
                    instance: instance, token: token)
            }
            applied = appliedDraft
            // Stage 66: specials omitted at creation make
            // the created backup partial, not verified.
            let created = String(
                format: NSLocalizedString("backup.result.created_format", comment: ""),
                receipt.backupURL.lastPathComponent,
                receipt.manifest.parts.joined(separator: ", ")
            )
            if let skipped = receipt.manifest
                .skippedSpecialFiles, skipped > 0 {
                outcome = .partial(
                    created + "\n" + String(
                        format: NSLocalizedString(
                            "backup.result.created_skipped_specials_format",
                            comment: ""),
                        skipped))
            } else {
                outcome = .verified(created)
            }
        } catch {
            apply(error: error, asFailure: true)
        }
    }

    private func performRestore() async {
        guard let plan, planIsCurrent, let descriptorIndex = plannedConfiguration?.descriptorIndex else { return }
        let appliedDraft = draft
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

            // Stage 47: post-commit warnings (journal sync,
            // version ledger, safety-backup removal, staged
            // warnings) were dropped here, so a restore with
            // known bookkeeping failures read verified.
            if receipt.isFullyVerified,
               receipt.result.warnings.isEmpty {
                applied = appliedDraft
                self.plan = nil
                plannedConfiguration = nil
                if isCurrentTarget(plan.target.id) {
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
                    Self.partialRestoreMessage(receipt))
            }
        } catch {
            apply(error: error, asFailure: true)
        }
    }

    /// Partial-restore verdict text. Stage 52: a group whose
    /// reread mismatched made the restore partial, but the
    /// message named only parts and warnings — with parts
    /// verified it read as an unexplained partial over the
    /// restored parts. Mismatched groups are named, as the
    /// intent path already names them.
    static func partialRestoreMessage(
        _ receipt: AppRestoreExecutionReceipt
    ) -> String {
        var message = String(
            format: NSLocalizedString(
                "backup.result.partial_format", comment: ""),
            receipt.verifiedParts.joined(separator: ", "),
            receipt.mismatchedParts.isEmpty
                ? receipt.result.restoredParts
                    .joined(separator: ", ")
                : receipt.mismatchedParts
                    .joined(separator: ", ")
        )
        if !receipt.mismatchedGroups.isEmpty {
            message += "\n"
                + NSLocalizedString(
                    "backup.plan.groups", comment: "")
                + ": "
                + receipt.mismatchedGroups
                    .joined(separator: ", ")
        }
        if !receipt.result.warnings.isEmpty {
            message += "\n" + receipt.result.warnings
                .joined(separator: "\n")
        }
        return message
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
           isCurrentTarget(instance.id) {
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
    /// Live scan/clean progress (0.3.9): real stage counts
    /// from the engines, throttled before they reach here.
    public private(set) var progress: CacheOperationProgress?
    /// Cancel tapped, engine unwinding: bar frozen, button
    /// disabled, stage text switches to cancelling.
    public private(set) var isCancelling = false
    private var progressThrottler: CacheProgressThrottler?
    private var progressOperationID: UUID?
    private var lastProgressSequence: UInt64 = 0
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
        entries.filter { !$0.excluded && !$0.limited && $0.identityVerified }
    }

    /// Entry IDs embed instance/path case (stage 44, as
    /// instance IDs stage 43): a rescan spelling the same
    /// entry differently must keep its selection and
    /// replace — not duplicate — its merged row.
    static func foldedSelection(
        _ selected: Set<String>,
        among entries: [CacheScanEntry]
    ) -> Set<String> {
        let folded = Set(selected.map { $0.lowercased() })
        return Set(entries.compactMap {
            folded.contains($0.id.lowercased()) ? $0.id : nil
        })
    }

    /// Entries that did not complete, as a unique-ID union:
    /// one entry can carry several failures and also appear in
    /// a skipped list (invalid entries record both), so summing
    /// the three counts double-counted it in the partial copy.
    /// IDs fold case-insensitively, like every other entry-ID
    /// comparison in the cleaner.
    static func failedEntryCount(_ result: CacheCleanResult) -> Int {
        Set(result.failures.map { $0.entryID.lowercased() })
            .union(result.skippedInvalidIDs.map { $0.lowercased() })
            .union(result.skippedExcludedIDs.map { $0.lowercased() })
            .count
    }

    public var selectedEntries: [CacheScanEntry] {
        // Selectable only (stage 19): a rescan can turn a
        // selected row limited/excluded, and leaving it in the
        // selection kept Apply enabled for an entry clean can
        // only skip, with its bytes in the dry-run total.
        let folded = Set(
            draft.selectedEntryIDs.map { $0.lowercased() })
        return selectableEntries.filter {
            folded.contains($0.id.lowercased())
        }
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
        // Covered-row dedup, like every scan total: a custom
        // row inside a selected outer row is not extra bytes.
        CacheScanner.withoutCovered(selectedEntries)
            .reduce(UInt64(0)) { $0 &+ $1.totalAllocatedBytes }
    }

    public var dryRunLogicalBytes: UInt64 {
        CacheScanner.withoutCovered(selectedEntries)
            .reduce(UInt64(0)) { $0 &+ $1.totalLogicalBytes }
    }

    public var knownBundleIDs: [String] {
        // Unknown containers carry their UUID as bundleID;
        // it is not an app identifier and must not enter
        // the exclusion picker (audit A8).
        Array(Set(entries.filter(\.identityVerified)
            .compactMap(\.bundleID))).sorted()
    }

    public var hasPendingWrite: Bool {
        report != nil && !scanIsStale && !selectedEntries.isEmpty
    }

    public var canApply: Bool {
        !isApplying && !isScanning && isAuthorized && hasPendingWrite
    }

    public func isSelected(_ entry: CacheScanEntry) -> Bool {
        draft.selectedEntryIDs.contains {
            $0.lowercased() == entry.id.lowercased()
        }
    }

    public func isBundleExcluded(_ bundleID: String) -> Bool {
        // Case-folded like the exclusion policy itself
        // (stage 38): a cached exclusion under another
        // spelling still excludes this row in the scan, so
        // the toggle must read excluded too.
        draft.excludedBundleIDs.contains {
            $0.lowercased() == bundleID.lowercased()
        }
    }

    public func toggleSelection(_ entry: CacheScanEntry) {
        guard !entry.excluded, !entry.limited,
              entry.identityVerified else { return }
        var ids = draft.selectedEntryIDs
        let variants = ids.filter {
            $0.lowercased() == entry.id.lowercased()
        }
        if variants.isEmpty {
            ids.insert(entry.id)
        } else {
            ids.subtract(variants)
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
        // Remove every case-variant spelling (stage 38):
        // inserting a second spelling beside a cached one
        // left the bundle excluded after "un-excluding" it.
        let variants = excluded.filter {
            $0.lowercased() == bundleID.lowercased()
        }
        if variants.isEmpty {
            excluded.insert(bundleID)
        } else {
            excluded.subtract(variants)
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
        guard isScanning || isApplying, !isCancelling else { return }
        isCancelling = true
        // Freeze the bar at the last published count; late
        // engine events must not advance it after cancel.
        progressThrottler?.stopAccepting()
        cancellation?.cancel()
    }

    /// Fresh throttler for one operation. Publishing hops to
    /// the main actor; the generation check inside the
    /// throttler plus the isScanning/isApplying guard here
    /// keep a late delivery from overwriting the end state.
    private func makeProgressThrottler() -> CacheProgressThrottler {
        // Ownership token for this operation: a main-actor
        // delivery queued by a previous operation must not
        // overwrite the next operation's progress, and the
        // throttler sequence keeps deliveries monotonic even
        // when a flush lands after a newer immediate publish.
        let operationID = UUID()
        progressOperationID = operationID
        lastProgressSequence = 0
        let throttler = CacheProgressThrottler {
            [weak self] progress, sequence in
            Task { @MainActor [weak self] in
                guard let self,
                      self.progressOperationID == operationID,
                      sequence > self.lastProgressSequence,
                      self.isScanning || self.isApplying,
                      !self.isCancelling
                else { return }
                self.lastProgressSequence = sequence
                self.progress = progress
            }
        }
        progressThrottler = throttler
        return throttler
    }

    private func endProgress(_ throttler: CacheProgressThrottler) {
        throttler.invalidate()
        if progressThrottler === throttler {
            progressThrottler = nil
            progressOperationID = nil
        }
        progress = nil
        isCancelling = false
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
           !cached.report.cancelled, cached.report.completed,
           Date().timeIntervalSince(cached.scannedAt) < Self.cacheLifetime {
            report = cached.report
            reportRoute = SystemAccessRouteStore.shared.route
            scannedConfiguration = cached.configuration
            crashLogAvailability = cached.crashLogAvailability
            draft.includeCrashLogs = cached.configuration.includeCrashLogs
            draft.minimumDisplayBytes = cached.configuration.minimumDisplayBytes
            draft.excludedBundleIDs = cached.configuration.excludedBundleIDs
            draft.excludedInstanceIDs = cached.configuration.excludedInstanceIDs
            let selectable = cached.report.entries.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            }
            draft.selectedEntryIDs = Self.foldedSelection(
                cached.selectedEntryIDs, among: selectable)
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
        let throttler = makeProgressThrottler()
        progress = CacheOperationProgress(
            stage: .acquiringAuthorization)
        defer {
            endProgress(throttler)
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
                            cancellation: token,
                            onProgress: { throttler.submit($0) }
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
            if result.report.cancelled || !result.report.completed {
                // Partial reports (limited containers, unreadable
                // identities) must not replay from cache as truth.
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

            let selectable = result.report.entries.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            }
            var ids = Self.foldedSelection(
                draft.selectedEntryIDs, among: selectable)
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
        let throttler = makeProgressThrottler()
        progress = CacheOperationProgress(
            stage: .acquiringAuthorization,
            stepIndex: 1, stepCount: 2)
        defer {
            endProgress(throttler)
            isApplying = false
            cancellation = nil
        }

        let entriesToClean = selectedEntries
        guard !entriesToClean.isEmpty else {
            return
        }

        let engine = service
        let request = scanRequest()
        let scannedAt = report?.scannedAt
        let previousReport = report
        let cleanRoute = SystemAccessRouteStore.shared.route
        let configurationBeforeClean = currentScanConfiguration
        var appliedDraft = draft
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
                            cancellation: token,
                            onProgress: { throttler.submit($0) }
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
            if rescanCancelled || cleanOutcome.rescanFailed {
                // Failed rescan: attempted entries vanished from
                // the merged list unconfirmed; stale until the
                // user rescans, never clean-driving.
                scannedConfiguration = nil
            } else if merged.entries.contains(where: { $0.id == "crash-logs" }),
                      configurationBeforeClean.includeCrashLogs {
                scannedConfiguration = configurationBeforeClean
            } else {
                scannedConfiguration = currentScanConfiguration
            }

            let cleanedFolded = Set(
                cleanOutcome.result.cleanedEntryIDs
                    .map { $0.lowercased() })
            // Fold only among selectable rows, like scan/cache
            // replay: a rescan row that came back limited,
            // excluded, or identity-unverified must drop out of
            // the selection instead of staying selected (and
            // keeping Apply armed) for an entry clean can only
            // skip.
            let selectableMerged = merged.entries.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            }
            draft.selectedEntryIDs = Self.foldedSelection(
                draft.selectedEntryIDs.filter {
                    !cleanedFolded.contains($0.lowercased())
                },
                among: selectableMerged)
            appliedDraft.selectedEntryIDs = Self.foldedSelection(
                appliedDraft.selectedEntryIDs.filter {
                    !cleanedFolded.contains($0.lowercased())
                },
                among: selectableMerged)

            if cleanOutcome.result.cancelled || rescanCancelled
                || !merged.completed {
                // Incomplete merged reports (limited containers,
                // unscanned crash logs) must not replay from the
                // cache as truth either — same rule as scan().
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
                applied = appliedDraft
                outcome = .verified(
                    String(
                        format: NSLocalizedString("cleaner.result.cleaned_format", comment: ""),
                        cleanOutcome.result.deletedItemCount,
                        AppSizeFormatter.text(cleanOutcome.result.deletedAllocatedBytes)
                    )
                )
            } else {
                // Partial: keep the surviving selection so the user can retry or discard.
                let failedCount = Self.failedEntryCount(
                    cleanOutcome.result)
                if failedCount == 0 {
                    // Rescan-only partial: every entry cleaned,
                    // but the rescan failed or did not complete,
                    // so nothing confirmed the result. Report
                    // what was deleted plus the rescan note —
                    // never "0 could not be completed".
                    outcome = .partial(
                        String(
                            format: NSLocalizedString("cleaner.result_format", comment: ""),
                            cleanOutcome.result.deletedItemCount,
                            AppSizeFormatter.text(
                                cleanOutcome.result.deletedAllocatedBytes)
                        ) + " " + (cleanOutcome.rescan.notes.first
                            ?? NSLocalizedString("cleaner.scan.incomplete", comment: ""))
                    )
                } else {
                    outcome = .partial(
                        String(
                            format: NSLocalizedString("cleaner.result.partial_format", comment: ""),
                            Set(cleanOutcome.result.cleanedEntryIDs
                                .map { $0.lowercased() }).count,
                            failedCount,
                            cleanOutcome.result.failures.first?.reason
                                ?? cleanOutcome.rescan.notes.first
                                ?? NSLocalizedString("cleaner.result.no_detail", comment: "")
                        )
                    )
                }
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
        if rescan.cancelled {
            // A cancelled rescan verified nothing (the service
            // returns it with no entries): keep the previous list
            // verbatim instead of rendering an empty/partial one
            // while files remain. Sizes are pre-clean and the
            // report is stale (completed/cancelled say so), so it
            // cannot drive another clean.
            return CacheScanReport(
                entries: previous.entries,
                checkedContainers: previous.checkedContainers,
                limitedContainers: previous.limitedContainers,
                excludedCount: previous.excludedCount,
                totalReclaimableLogicalBytes:
                    previous.totalReclaimableLogicalBytes,
                totalReclaimableAllocatedBytes:
                    previous.totalReclaimableAllocatedBytes,
                totalHardLinkDuplicatesSkipped:
                    previous.totalHardLinkDuplicatesSkipped,
                completed: false,
                cancelled: true,
                hasUnscannedScope: true,
                notes: (previous.notes + rescan.notes).reduce(
                    into: [String]()
                ) { if !$0.contains($1) { $0.append($1) } },
                scannedAt: previous.scannedAt
            )
        }
        // Keep previous entries the rescan did not replace
        // (deselected); rescan entries win on ID, never duplicates.
        let rescannedFolded = Set(
            rescan.entries.map { $0.id.lowercased() })
        let cleanedFolded = Set(
            cleanedEntryIDs.map { $0.lowercased() })
        let kept = previous.entries.filter {
            !rescannedFolded.contains($0.id.lowercased())
                && (!cleanedFolded.contains($0.id.lowercased())
                    || rescan.cancelled)
        }
        var entries = kept + rescan.entries
        entries.sort {
            if $0.totalAllocatedBytes != $1.totalAllocatedBytes {
                return $0.totalAllocatedBytes > $1.totalAllocatedBytes
            }
            return $0.totalLogicalBytes > $1.totalLogicalBytes
        }
        // Same covered-row dedup as every scan totals path
        // (stage 18): summing raw entries double-counted a
        // custom row already inside a kept outer row.
        let reclaimable = CacheScanner.withoutCovered(
            entries.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            })
        // Limited containers no entry row names (identity
        // unreadable / walk stopped early, stage 23) are part
        // of limitedContainers: recomputing it from rows alone
        // dropped them from the merged display count while
        // their note stayed. The rescan re-enumerates the
        // root, so its unnamed remainder is current for
        // identity-unreadable containers — but a scoped rescan
        // deliberately suppresses the LiveContainer-guest
        // remainder (stage 34), which the previous full scan
        // counted and the merged note still names. Taking the
        // max keeps that remainder instead of dropping it
        // from the count on every scoped clean (stage 35);
        // overcounting a since-resolved identity remainder is
        // the conservative direction.
        let rescanHidden = max(
            0,
            rescan.limitedContainers - rescan.entries
                .filter {
                    $0.limited
                        && (!$0.excluded || !$0.identityVerified)
                }.count)
        let previousHidden = max(
            0,
            previous.limitedContainers - previous.entries
                .filter {
                    $0.limited
                        && (!$0.excluded || !$0.identityVerified)
                }.count)
        // Gate stage 4: a scoped rescan whose target went
        // missing counts every unidentified container in
        // its unnamed remainder (the missing target may be
        // one of them), including unknown containers the
        // previous full scan already shows as rows and this
        // merge keeps. Those kept rows are counted in the
        // entries term below, so backing them out of the
        // rescan remainder stops one unknown container
        // showing as two. Only kept rows back out — a
        // full rescan replaces the previous unknown row,
        // so its remainder is genuinely unnamed — and only
        // from the rescan side: previousHidden already
        // excludes previous rows, and the stage-35 max
        // still preserves it. The kept row itself stays
        // counted, so the total never drops to zero while
        // an unknown container is on screen, and completed
        // below still requires both scans completed.
        func keptUnknownKey(_ entry: CacheScanEntry) -> String {
            if let instanceID = entry.instanceID,
                !instanceID.isEmpty
            {
                return "instance:" + instanceID.lowercased()
            }
            if let containerPath = entry.containerPath,
                !containerPath.isEmpty
            {
                return "path:" + containerPath.lowercased()
            }
            return "row:" + entry.id.lowercased()
        }
        let keptUnknownContainers = Set(
            kept.filter { $0.limited && !$0.identityVerified }
                .map(keptUnknownKey)).count
        let hiddenLimited = max(
            max(0, rescanHidden - keptUnknownContainers),
            previousHidden)
        return CacheScanReport(
            entries: entries,
            checkedContainers: previous.checkedContainers,
            limitedContainers: entries
                .filter {
                    $0.limited
                        && (!$0.excluded || !$0.identityVerified)
                }.count
                + hiddenLimited,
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
            hasUnscannedScope: previous.hasUnscannedScope
                || rescan.hasUnscannedScope,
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
