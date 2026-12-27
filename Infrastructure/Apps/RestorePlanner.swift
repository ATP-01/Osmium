import Darwin
import Foundation

/// Thrown by an injectable `AppRestoreFaultHook` to simulate a sudden process termination (SIGKILL / power loss),
/// intentionally leaving the active journal and partial container state on disk for startup recovery.
public struct AppRestoreSimulatedCrash: Error, Sendable, Equatable {
    public let stage: AppRestoreFaultStage
    public init(stage: AppRestoreFaultStage) {
        self.stage = stage
    }
}

/// Plans, executes, rolls back, and recovers interrupted app/group restores with strict instance isolation.
/// Ported from WQFiles `WQApps.m` (`wq_restore_backup`, `wq_recover_interrupted_restore`) and `WQAppsSupport.h`,
/// composed with Osmium's versioning, transaction journal, and asset locking via narrow protocols.
public final class RestorePlanner: Sendable {
    private let resolver: InstanceResolver
    private let importer: BackupImporter
    private let journalStore: any AppTransactionJournalProtocol
    private let versionLedger: (any AppVersionLedgerProtocol)?
    private let assetLock: (any AppAssetLockProtocol)?
    private let backupRootURL: URL
    private let stagingParentURL: URL

    public init(
        resolver: InstanceResolver,
        importer: BackupImporter = BackupImporter(),
        journalStore: any AppTransactionJournalProtocol,
        backupRootURL: URL,
        stagingParentURL: URL? = nil,
        versionLedger: (any AppVersionLedgerProtocol)? = nil,
        assetLock: (any AppAssetLockProtocol)? = nil
    ) {
        self.resolver = resolver
        self.importer = importer
        self.journalStore = journalStore
        self.backupRootURL = backupRootURL
        self.stagingParentURL = stagingParentURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumAppRestoreStaging", isDirectory: true)
        self.versionLedger = versionLedger
        self.assetLock = assetLock
    }

    // MARK: - Plan Restore

    /// Inspects the backup, re-validates target instance identity, verifies no active journal blocks restores,
    /// computes live-vs-backup diff, and produces an explicit `AppRestorePlan`.
    public func planRestore(
        backupURL: URL,
        descriptorIndex: Int = 0,
        target: AppInstance,
        mergeSemantics: BackupMergeSemantics? = nil,
        includeGroups: [String]? = nil,
        keepSafetyBackupAfterSuccess: Bool = true,
        tolerateChangingSource: Bool = false,
        computeDiff: Bool = true,
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppRestorePlan {
        try await assertJournalAllowsNewRestore()
        _ = try resolver.validateInstance(target)
        try refuseTargetContainingOwnState(
            canonicalTarget: AppPathSafety.canonicalPath(
                target.dataContainerPath))

        let descriptors = try importer.inspectBackup(at: backupURL)
        guard descriptors.indices.contains(descriptorIndex) else {
            throw AppEngineError.unsupportedArchiveFormat("No backup descriptor found at index \(descriptorIndex)")
        }
        let descriptor = descriptors[descriptorIndex]
        // Case-folded (stage 38): a backup recorded under a
        // case-variant spelling is the same app (stage 37
        // intent lookup already resolves it to this target).
        guard descriptor.bundleID.lowercased()
            == target.bundleID.lowercased() else {
            throw AppEngineError.instanceIsolationViolation(expected: target.bundleID, actual: descriptor.bundleID)
        }

        let effectiveMerge = mergeSemantics ?? descriptor.defaultMergeSemantics
        let allowedParts = AppPathSafety.backupParts(for: target.bundleID)
        let partsToRestore = allowedParts.filter { descriptor.parts.contains($0) }
        guard !partsToRestore.isEmpty else {
            throw AppEngineError.missingBackupParts("Backup contains no restorable parts for \(target.bundleID)")
        }

        let partsToPurge: [String]
        // Stage 59: a generic archive/folder carrying a
        // declared complete native/WQ scope (stage 58)
        // defaults to exactRestore, but the imported-format
        // gate below never purged its absent parts — a
        // zipped native Documents-only backup verified
        // exact while live Library stood untouched, unlike
        // the same backup as a native folder. Purge when
        // exact was chosen for a native backup or for a
        // descriptor whose declared default is exact
        // (complete declared scope); a plain imported
        // backup the user flips to exact still does not
        // purge absent parts it never declared complete.
        if effectiveMerge == .exactRestore
            && (!descriptor.format.isImportedFormat
                || descriptor.defaultMergeSemantics
                    == .exactRestore) {
            partsToPurge = allowedParts.filter { !partsToRestore.contains($0) }
        } else {
            partsToPurge = []
        }

        let requestedGroups = includeGroups ?? descriptor.groups
        // Case-folded (stage 40, as descriptor/target stage
        // 38): a group recorded under a case-variant spelling
        // is the same group; the exact key lookup silently
        // dropped it from the plan, and the restore then
        // verified as fully restored without it. Plan under
        // the on-disk spelling the target carries.
        var seenGroups = Set<String>()
        var groupsToRestore: [String] = []
        var droppedGroups: [String] = []
        for requested in requestedGroups {
            // Stage 44: an explicitly requested group the
            // backup does not carry planned cleanly (target
            // path exists) and failed only in execute, after
            // live parts were restored and rolled back. The
            // descriptor is the scope: no staged copy, no plan.
            if includeGroups != nil,
               !descriptor.groups.contains(where: {
                   $0.lowercased() == requested.lowercased()
               }) {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(requested) is not in the backup.")
            }
            // Stage 43: a group with no target path was
            // silently dropped, and the restore then verified
            // as fully restored without it (the stage-40
            // shape, unmatched instead of case-variant). An
            // explicitly requested group fails planning; a
            // descriptor group is named as dropped so the
            // result reads partial instead of blocking the
            // whole restore over a group container that may
            // not exist yet.
            guard let onDisk = target.appGroupPaths.keys.first(
                where: {
                    $0.lowercased() == requested.lowercased()
                }) else {
                if includeGroups != nil {
                    throw AppEngineError.restoreTargetNotFound(
                        "App Group \(requested) has no target path.")
                }
                if !droppedGroups.contains(where: {
                    $0.lowercased() == requested.lowercased()
                }) {
                    droppedGroups.append(requested)
                }
                continue
            }
            // Stage 47: the target path itself is validated
            // against discovery roots, not trusted from the
            // instance record (see isValidGroupTargetPath).
            guard let targetPath = target.appGroupPaths[onDisk],
                  resolver.isValidGroupTargetPath(
                    targetPath, groupID: onDisk,
                    for: target) else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(requested) target path is not a group container.")
            }
            if seenGroups.insert(onDisk.lowercased()).inserted {
                groupsToRestore.append(onDisk)
            }
        }
        groupsToRestore.sort()
        droppedGroups.sort()

        var diff: BackupDiffSummary?
        var planWarnings: [String] = []
        if computeDiff {
            let tempStageParent = stagingParentURL.appendingPathComponent("plan-diff-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempStageParent, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempStageParent) }

            let staged = try importer.stageBackup(
                descriptor: descriptor,
                into: tempStageParent,
                targetInstance: target,
                cancellation: cancellation
            )
            planWarnings = staged.warnings
            // Stage 63: entries staging skipped (symlinks/
            // specials) are an omission the plan surface
            // must name before commit, like pruned and
            // keychain warnings (stage 60) — only the
            // post-restore result named them.
            if staged.skippedSymlinks > 0 {
                planWarnings.append(
                    "\(staged.skippedSymlinks) staged entry/entries were skipped during import and will not be restored.")
            }
            diff = try computeCombinedDiff(
                staged: staged,
                target: target,
                partsToPurge: partsToPurge,
                cancellation: cancellation
            )
        }

        return AppRestorePlan(
            target: target,
            backupSourcePath: backupURL.path,
            format: descriptor.format,
            mergeSemantics: effectiveMerge,
            partsToRestore: partsToRestore,
            partsToPurge: partsToPurge,
            protectedEntries: target.protectedEntryNames,
            groupsToRestore: groupsToRestore,
            droppedGroups: droppedGroups,
            warnings: planWarnings,
            expectedDiff: diff,
            keepSafetyBackupAfterSuccess: keepSafetyBackupAfterSuccess,
            tolerateChangingSource: tolerateChangingSource
        )
    }

    // MARK: - Execute Restore (wq_restore_backup)

    public func executeRestore(
        plan: AppRestorePlan,
        descriptorIndex: Int = 0,
        taskID: UUID = UUID(),
        faultHook: (any AppRestoreFaultHook)? = nil,
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppRestoreExecutionResult {
        if let assetLock {
            return try await assetLock.withAssetLock(for: plan.target.asset.id) { [self] in
                try await self.executeRestoreUnlocked(
                    plan: plan,
                    descriptorIndex: descriptorIndex,
                    taskID: taskID,
                    faultHook: faultHook,
                    cancellation: cancellation
                )
            }
        }
        return try await executeRestoreUnlocked(
            plan: plan,
            descriptorIndex: descriptorIndex,
            taskID: taskID,
            faultHook: faultHook,
            cancellation: cancellation
        )
    }

    private func executeRestoreUnlocked(
        plan: AppRestorePlan,
        descriptorIndex: Int,
        taskID: UUID,
        faultHook: (any AppRestoreFaultHook)?,
        cancellation: AppCancellationToken?
    ) async throws -> AppRestoreExecutionResult {
        try await assertJournalAllowsNewRestore()
        let verifiedIdentity = try resolver.validateInstance(plan.target)
        try refuseTargetContainingOwnState(
            canonicalTarget: verifiedIdentity.canonicalPath)

        let backupURL = URL(fileURLWithPath: plan.backupSourcePath)
        let descriptors = try importer.inspectBackup(at: backupURL)
        guard descriptors.indices.contains(descriptorIndex) else {
            throw AppEngineError.unsupportedArchiveFormat("Backup descriptor missing at \(plan.backupSourcePath)")
        }
        let descriptor = descriptors[descriptorIndex]
        guard descriptor.bundleID.lowercased()
            == plan.target.bundleID.lowercased() else {
            throw AppEngineError.instanceIsolationViolation(expected: plan.target.bundleID, actual: descriptor.bundleID)
        }
        // Stage 43: execute re-validates the plan itself
        // before staging/safety/journal. Plan parts were
        // trusted verbatim: a stale/forged plan naming a
        // part outside the whitelist (or purging under
        // preserveExtra, or restoring a part the descriptor
        // does not carry) purged/copied it unchecked, and a
        // case-variant group key failed only after the
        // safety backup and journal. Groups normalize to
        // the on-disk spelling the target carries.
        let allowedParts = AppPathSafety.backupParts(
            for: plan.target.bundleID)
        // Stage 60: the purge set is derived, not chosen.
        // A stale/forged exact plan purging a subset of
        // the absent parts (or none) verified exact while
        // a declared-absent part stood untouched, and no
        // warning named it — omitted-parts warnings only
        // cover parts the descriptor carries. Execute
        // accepts exactly the purge planRestore derives
        // for this merge/descriptor/restore set.
        let purgeEligible = plan.mergeSemantics
            == .exactRestore
            && (!descriptor.format.isImportedFormat
                || descriptor.defaultMergeSemantics
                    == .exactRestore)
        let expectedPurge = purgeEligible
            ? allowedParts.filter {
                !plan.partsToRestore.contains($0)
            }
            : []
        guard descriptor.format == plan.format,
              !plan.partsToRestore.isEmpty,
              Set(plan.partsToRestore).count
                  == plan.partsToRestore.count,
              plan.partsToRestore.allSatisfy({
                  allowedParts.contains($0)
                      && descriptor.parts.contains($0)
              }),
              Set(plan.partsToPurge).count
                  == plan.partsToPurge.count,
              plan.partsToPurge.allSatisfy({
                  allowedParts.contains($0)
                      && !plan.partsToRestore.contains($0)
              }),
              Set(plan.partsToPurge)
                  == Set(expectedPurge)
        else {
            throw AppEngineError.missingBackupParts(
                "Restore plan parts do not match the backup.")
        }
        // Stage 44: planned/dropped groups must be groups
        // the backup actually carries, disjoint and folded-
        // unique. A group outside the descriptor failed only
        // after staging, safety backup, journal and live part
        // mutation (staged-copy lookup), forcing a rollback
        // for a plan that was never executable; a dropped
        // group outside the descriptor (or also restored)
        // misstates the result scope either way.
        let descriptorGroups = Set(
            descriptor.groups.map { $0.lowercased() })
        let plannedFolded = plan.groupsToRestore.map {
            $0.lowercased()
        }
        let droppedFolded = plan.droppedGroups.map {
            $0.lowercased()
        }
        guard plannedFolded.allSatisfy(descriptorGroups.contains),
              droppedFolded.allSatisfy(descriptorGroups.contains),
              Set(droppedFolded).count == droppedFolded.count,
              Set(plannedFolded).isDisjoint(
                  with: Set(droppedFolded))
        else {
            throw AppEngineError.restoreTargetNotFound(
                "Restore plan groups do not match the backup.")
        }
        // Stage 44: protected entries derive from the
        // validated target, never the plan. A plan carrying
        // an empty/extra set purged container metadata (group
        // target) or skipped restoring named entries while
        // the reread excused them as protected.
        let protectedEntries = plan.target.protectedEntryNames
        var groupsToRestore: [String] = []
        var seenPlanGroups = Set<String>()
        for requested in plan.groupsToRestore {
            guard let onDisk = plan.target.appGroupPaths.keys
                .first(where: {
                    $0.lowercased() == requested.lowercased()
                }) else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(requested) has no target path.")
            }
            guard let targetPath =
                    plan.target.appGroupPaths[onDisk],
                  resolver.isValidGroupTargetPath(
                    targetPath, groupID: onDisk,
                    for: plan.target) else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(requested) target path is not a group container.")
            }
            if seenPlanGroups.insert(onDisk.lowercased()).inserted {
                groupsToRestore.append(onDisk)
            }
        }

        let fm = FileManager.default
        try fm.createDirectory(at: stagingParentURL, withIntermediateDirectories: true)

        // 1. Stage and verify backup contents BEFORE creating safety backup or touching live data.
        let staged = try importer.stageBackup(
            descriptor: descriptor,
            into: stagingParentURL,
            targetInstance: plan.target,
            cancellation: cancellation
        )
        defer { try? fm.removeItem(at: staged.stagingRootURL) }

        // Stage 45: every planned group must have a staged
        // copy before the safety backup/journal/live parts.
        // A descriptor group whose archive was missing
        // staged nothing (inspect listed it, stage skipped
        // it) and failed only in the group loop, after
        // parts were restored and rolled back — the
        // stage-44 shape one layer down.
        // Stage 46: every planned part must have staged,
        // before the safety backup/journal/live parts. A
        // descriptor claiming a part the source did not
        // actually carry (IconTweak2 always claims
        // Documents+Library; a Data archive with only
        // Documents stages one) failed only in applyPart,
        // after live parts were restored and rolled back —
        // the stage-45 group shape for parts.
        for part in plan.partsToRestore {
            guard staged.restoredParts.contains(part) else {
                throw AppEngineError.missingBackupParts(
                    "Backup part \(part) has no staged copy.")
            }
        }
        for groupID in groupsToRestore {
            guard staged.groupStagingRoots.keys.contains(
                where: {
                    $0.lowercased() == groupID.lowercased()
                }) else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(groupID) has no staged copy.")
            }
        }

        // 2. Create verified safety backup of live data (and selected groups) BEFORE touching live container.
        let safetyOutcome = try await importer.createNativeBackup(
            for: plan.target,
            in: backupRootURL,
            resolver: resolver,
            reason: "Before restore",
            note: "Safety backup before restore",
            tolerateChangingSource: plan.tolerateChangingSource,
            versionLedger: versionLedger,
            taskID: taskID
        )
        let safetyURL = safetyOutcome.backupURL

        var groupSafetyPaths: [String: String] = [:]
        var groupSafetySkippedSpecials = 0
        var groupTargetPaths: [String: String] = [:]
        // Stage 42: until the journal lands, a throw here
        // (group target missing/not a directory, safety copy
        // failed) must not orphan the safety backup — it
        // listed in history as a "Before restore" backup for
        // a restore that never started — nor the group
        // safety copies. Once the journal is saved the
        // safety copies are recovery state and stay.
        var discardPreJournalSafety = true
        defer {
            if discardPreJournalSafety {
                try? fm.removeItem(at: safetyURL)
                for gSafety in groupSafetyPaths.values {
                    try? fm.removeItem(atPath: gSafety)
                }
            }
        }
        for groupID in groupsToRestore {
            guard let targetGroupPath = plan.target.appGroupPaths[groupID] else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(groupID) has no target path.")
            }
            groupTargetPaths[groupID] = targetGroupPath
            let groupInstance = AppInstance(
                deviceID: plan.target.deviceID,
                bundleID: groupID,
                displayName: groupID,
                origin: plan.target.origin,
                containerKind: .appGroup,
                dataContainerPath: targetGroupPath,
                dataIdentity: inspectDirectoryIdentity(at: targetGroupPath),
                metadataSource: .containerMetadata
            )
            switch PosixStat.lstat(path: targetGroupPath) {
            case .success(let st) where st.isDirectory:
                let groupSafety = try await createRawGroupSafetyBackup(
                    groupInstance: groupInstance,
                    in: backupRootURL
                )
                groupSafetyPaths[groupID] = groupSafety.url.path
                groupSafetySkippedSpecials
                    += groupSafety.skippedSpecialFiles
            case .failure(let err)
            where err.posixErrno == ENOENT
                || err.posixErrno == ENOTDIR:
                // Stage 41: a group the restore creates must
                // still roll back. Record an empty safety
                // backup so rollback purges what the restore
                // put there instead of leaving it behind
                // while reporting a clean rollback.
                let groupSafety = try createEmptyGroupSafetyBackup(
                    groupInstance: groupInstance,
                    in: backupRootURL
                )
                groupSafetyPaths[groupID] = groupSafety.path
            default:
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(groupID) target is not a directory.")
            }
        }

        // 3. Persist durable Active restore journal (barrier before first live mutation).
        let transactionID = UUID()
        var journal = AppRestoreJournal(
            format: 2,
            transactionID: transactionID,
            taskID: taskID,
            state: .active,
            bundleID: plan.target.bundleID,
            instanceID: plan.target.id,
            assetID: plan.target.asset.id,
            containerPath: verifiedIdentity.canonicalPath,
            backupPath: plan.backupSourcePath,
            safetyBackupPath: safetyURL.path,
            containerDevice: verifiedIdentity.device,
            containerInode: verifiedIdentity.inode,
            isGroup: plan.target.isGroupContainer,
            isLiveContainer: plan.target.origin.isLiveContainer,
            groupSafetyPaths: groupSafetyPaths,
            groupTargetPaths: groupTargetPaths,
            groupSafetySkippedSpecialFiles:
                groupSafetySkippedSpecials > 0
                ? groupSafetySkippedSpecials : nil
        )

        do {
            _ = try await journalStore.saveRestoreJournal(journal)
            // Journal landed: safety copies are recovery
            // state now. A sync failure after this point
            // must not delete the safety backup the active
            // journal points at (stage 42).
            discardPreJournalSafety = false
            try await syncWriteJournal(journal, phase: .writing, backupVersionID: safetyOutcome.versionRecord?.id ?? UUID())
        } catch {
            throw error
        }

        // 4. Perform live mutations with rollback protection.
        var restoredParts: [String] = []
        var purgedParts: [String] = []
        var restoredGroups: [String] = []

        do {
            try await faultHook?.shouldInterrupt(at: .afterActiveJournalBeforeMutation)

            for (index, part) in plan.partsToRestore.enumerated() {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                _ = try resolver.validateInstance(plan.target)

                let srcPartPath = plan.target.isGroupContainer
                    ? staged.dataPartRootURL.path
                    : staged.dataPartRootURL.appendingPathComponent(part, isDirectory: true).path
                let dstPartPath = plan.target.isGroupContainer
                    ? verifiedIdentity.canonicalPath
                    : (verifiedIdentity.canonicalPath as NSString).appendingPathComponent(part)

                try applyPart(
                    from: srcPartPath,
                    to: dstPartPath,
                    rootPath: verifiedIdentity.canonicalPath,
                    mergeSemantics: plan.mergeSemantics,
                    protectedEntries: protectedEntries
                )
                restoredParts.append(part)

                if index == 0 {
                    try await faultHook?.shouldInterrupt(at: .afterFirstPartRestoredBeforeCommit)
                }
            }

            // Purge absent parts only for exactRestore on a
            // native or declared-complete backup (stage 59).
            for part in plan.partsToPurge {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                _ = try resolver.validateInstance(plan.target)
                let dstPartPath = (verifiedIdentity.canonicalPath as NSString).appendingPathComponent(part)
                let purgeOutcome = try SafeTreeOperations.purgeDirectoryContents(
                    at: dstPartPath,
                    protectedTopLevel: protectedEntries
                )
                guard purgeOutcome.failedPaths.isEmpty else {
                    throw AppEngineError.ioFailed(
                        "Failed to purge \(part): \(purgeOutcome.failedPaths.joined(separator: ", "))"
                    )
                }
                purgedParts.append(part)
            }

            // Ensure standard subdirectories exist (respecting LiveContainer vs native differences).
            for dir in plan.target.standardDataSubdirectories {
                // Stage 47: no createDirectory through a
                // restored/planted symlink component.
                try SafeTreeOperations
                    .ensureStandardSubdirectory(
                        rootPath:
                            verifiedIdentity.canonicalPath,
                        relativePath: dir)
            }

            // Restore selected App Groups strictly into the target instance's isolated group paths.
            for groupID in groupsToRestore {
                // Stage 46: cancellation was only checked in
                // the part/purge loops; a cancel landing
                // there still restored every group and
                // committed.
                if cancellation?.isCancelled == true {
                    throw AppEngineError.cancelled
                }
                // Staged roots key off the descriptor's group
                // spelling, the plan off the on-disk one
                // (stage 40): fold the staged lookup too, or a
                // case-variant group fails here after planning
                // cleanly.
                guard let stagedGroupURL = staged.groupStagingRoots
                        .first(where: {
                            $0.key.lowercased()
                                == groupID.lowercased()
                        })?.value,
                      let targetGroupPath = plan.target.appGroupPaths[groupID] else {
                    // A planned group with no staged copy or no target
                    // path is a mismatched restore, not a silent skip.
                    throw AppEngineError.restoreTargetNotFound(
                        "App Group \(groupID) has no staged copy or target path."
                    )
                }
                try applyPart(
                    from: stagedGroupURL.path,
                    to: targetGroupPath,
                    rootPath: nil,
                    mergeSemantics: plan.mergeSemantics,
                    protectedEntries: [AppPathSafety.containerMetadataFileName]
                )
                for dir in ["Library/Caches", "Library/Preferences"] {
                    try SafeTreeOperations
                        .ensureStandardSubdirectory(
                            rootPath: targetGroupPath,
                            relativePath: dir)
                }
                restoredGroups.append(groupID)
            }

            if cancellation?.isCancelled == true {
                throw AppEngineError.cancelled
            }
            // Final identity verification before committing journal.
            _ = try resolver.validateInstance(plan.target)

            try await faultHook?.shouldInterrupt(at: .onCommitJournal)

            // 5. Commit journal (point of no return).
            journal.state = .committed
            journal.updatedAt = Date()
            _ = try await journalStore.saveRestoreJournal(journal)

            // Stage 45: past the commit save, bookkeeping
            // failures (write-journal sync, version ledger)
            // must not fall into the rollback catch below:
            // the journal on disk already reads committed,
            // so a rollback that itself failed left partial
            // state recovery would treat as committed and
            // clean up. Report them as warnings instead —
            // the restore happened.
            var resultWarnings = staged.warnings
            // Stage 66: safety copies that omitted live
            // specials cannot roll them back; name it
            // instead of verifying the restore clean.
            let safetySkipped = Self.saturatingSum(
                safetyOutcome.manifest
                    .skippedSpecialFiles ?? 0,
                groupSafetySkippedSpecials)
            if safetySkipped > 0 {
                resultWarnings.append(
                    "Safety backup omitted \(safetySkipped) special file(s) that could not be copied.")
            }
            if !plan.droppedGroups.isEmpty {
                resultWarnings.append(
                    "App Groups not restored (no target path): "
                        + plan.droppedGroups.joined(
                            separator: ", "))
            }
            // Stage 48: declared backup content this restore
            // did not apply is named, never hidden behind a
            // verified verdict (stage 47 fixed the export
            // side; restore still verified clean while
            // importer-ignored entries, declared-but-unrestored
            // parts and skipped archive links were omitted).
            let omittedParts = descriptor.parts.filter {
                !plan.partsToRestore.contains($0)
            }
            if !omittedParts.isEmpty {
                resultWarnings.append(
                    "Declared parts not restored: "
                        + omittedParts.joined(separator: ", "))
            }
            // Stage 54: the group shape of the same omission.
            // A descriptor group in neither groupsToRestore
            // nor droppedGroups — an explicit-subset plan, or
            // a stale/forged plan that lost a group — restored
            // nothing for it and verified clean, while an
            // omitted part above read partial. Name every
            // declared group this restore did not apply,
            // folded-deduped like the descriptor itself.
            let accountedGroups = Set(
                (plan.groupsToRestore + plan.droppedGroups)
                    .map { $0.lowercased() })
            var omittedGroups: [String] = []
            for groupID in descriptor.groups
            where !accountedGroups.contains(
                groupID.lowercased())
                && !omittedGroups.contains(where: {
                    $0.lowercased() == groupID.lowercased()
                }) {
                omittedGroups.append(groupID)
            }
            if !omittedGroups.isEmpty {
                resultWarnings.append(
                    "Declared App Groups not restored: "
                        + omittedGroups.sorted().joined(
                            separator: ", "))
            }
            if !descriptor.ignoredEntries.isEmpty {
                resultWarnings.append(
                    "Ignored backup entries not restored: "
                        + descriptor.ignoredEntries.joined(
                            separator: ", "))
            }
            if staged.skippedSymlinks > 0 {
                resultWarnings.append(
                    "\(staged.skippedSymlinks) staged entry/entries were skipped during import and not restored.")
            }
            do {
                try await syncWriteJournal(journal, phase: .completed, backupVersionID: safetyOutcome.versionRecord?.id ?? UUID())
            } catch {
                resultWarnings.append(
                    "Restore committed; write journal sync failed: "
                        + error.localizedDescription)
            }

            var committedVersionID: UUID?
            if let versionLedger {
                let entries = restoredParts.map { part in
                    VersionEntry(
                        relativePath: part,
                        existed: true,
                        blobDigest: staged.partHashes[part],
                        bytes: 0
                    )
                }
                do {
                    let record = try await versionLedger.recordVersion(
                        asset: plan.target.asset,
                        relativePath: verifiedIdentity.canonicalPath,
                        direction: .restoreCommit,
                        taskID: taskID,
                        note: "Restored \(plan.target.bundleID) (\(plan.mergeSemantics.rawValue))",
                        entries: entries,
                        pinned: false
                    )
                    committedVersionID = record.id
                } catch {
                    resultWarnings.append(
                        "Restore committed; version record failed: "
                            + error.localizedDescription)
                }
            }

            var journalCleared = false
            do {
                try await journalStore.removeActiveRestoreJournal()
                journalCleared = true
            } catch {
                journalCleared = false
                // Stage 53: journalCleared=false alone made
                // the receipt partial with no named cause —
                // parts/groups verified and warnings empty
                // read as an unexplained partial in the UI
                // and intent error (the stage-52 shape, one
                // field over). Name it like every other
                // post-commit bookkeeping failure; the
                // committed journal also explains why the
                // safety backup below is kept.
                resultWarnings.append(
                    "Restore committed; active journal could not be cleared: "
                        + error.localizedDescription)
            }

            var safetyKept = true
            if !plan.keepSafetyBackupAfterSuccess && journalCleared {
                try? fm.removeItem(at: safetyURL)
                for gSafety in groupSafetyPaths.values {
                    try? fm.removeItem(atPath: gSafety)
                }
                // Stage 43: removal is verified, not assumed —
                // a failed remove reported safetyBackupKept
                // false while the backup still listed in
                // history.
                if fm.fileExists(atPath: safetyURL.path)
                    || groupSafetyPaths.values.contains(where: {
                        fm.fileExists(atPath: $0)
                    }) {
                    resultWarnings.append(
                        "Safety backup could not be removed.")
                } else {
                    safetyKept = false
                }
            }

            return AppRestoreExecutionResult(
                transactionID: transactionID,
                restoredParts: restoredParts,
                purgedParts: purgedParts,
                restoredGroups: restoredGroups,
                safetyBackupPath: safetyKept ? safetyURL.path : nil,
                safetyBackupKept: safetyKept,
                preRestoreVersionID: safetyOutcome.versionRecord?.id,
                committedVersionID: committedVersionID,
                rolledBack: false,
                journalCleared: journalCleared,
                warnings: resultWarnings,
                droppedGroups: plan.droppedGroups
            )
        } catch let crash as AppRestoreSimulatedCrash {
            // Simulated process kill: leave Active journal & partial disk state intact for recovery test.
            throw crash
        } catch {
            // Ordinary runtime failure: roll back from safety backup immediately.
            let rollbackOK: Bool
            do {
                try rollbackContainerAndGroups(from: journal)
                rollbackOK = true
            } catch {
                rollbackOK = false
            }
            if rollbackOK {
                journal.state = .committed
                journal.updatedAt = Date()
                _ = try? await journalStore.saveRestoreJournal(journal)
                try? await journalStore.removeActiveRestoreJournal()
                try? await syncWriteJournal(journal, phase: .failed, backupVersionID: safetyOutcome.versionRecord?.id ?? UUID())
            } else {
                try? await syncWriteJournal(journal, phase: .rollingBack, backupVersionID: safetyOutcome.versionRecord?.id ?? UUID())
            }
            throw error
        }
    }

    // MARK: - Interrupted Restore Recovery (wq_recover_interrupted_restore)

    /// Scans for an interrupted restore journal at startup and recovers, cleans up, or sets it aside safely.
    public func recoverInterruptedRestore() async throws -> InterruptedRestoreRecoveryResult {
        let loaded: AppRestoreJournal?
        do {
            loaded = try await journalStore.loadActiveRestoreJournal()
        } catch {
            let aside = try? await journalStore.setAsideUnreadableJournal(reason: error.localizedDescription)
            return InterruptedRestoreRecoveryResult(
                foundJournal: true,
                fate: .setAside,
                recovered: false,
                setAsideJournalPath: aside?.path,
                journalCleared: aside != nil,
                message: "Unreadable restore journal set aside; safety backup preserved."
            )
        }

        guard var journal = loaded else {
            return InterruptedRestoreRecoveryResult(
                foundJournal: false,
                message: "No active restore journal found."
            )
        }

        if journal.state == .committed {
            try await journalStore.removeActiveRestoreJournal()
            return InterruptedRestoreRecoveryResult(
                foundJournal: true,
                fate: nil,
                recovered: false,
                bundleID: journal.bundleID,
                instanceID: journal.instanceID,
                safetyBackupPath: journal.safetyBackupPath,
                journalCleared: true,
                message: "Cleaned up already-committed restore journal."
            )
        }

        if journal.state != .active {
            let aside = try? await journalStore.setAsideUnreadableJournal(reason: "Unknown journal state")
            return InterruptedRestoreRecoveryResult(
                foundJournal: true,
                fate: .setAside,
                recovered: false,
                bundleID: journal.bundleID,
                instanceID: journal.instanceID,
                safetyBackupPath: journal.safetyBackupPath,
                setAsideJournalPath: aside?.path,
                journalCleared: aside != nil,
                message: "Unknown restore journal state set aside for manual inspection."
            )
        }

        let fieldsValid = journal.format == 2
            && AppPathSafety.isValidBundleID(journal.bundleID)
            && !journal.instanceID.isEmpty
            && !journal.assetID.isEmpty
            && !journal.containerPath.isEmpty
            && !journal.safetyBackupPath.isEmpty
            && !journal.backupPath.isEmpty
            && journal.containerDevice > 0
            && journal.containerInode > 0
            && (journal.groupSafetySkippedSpecialFiles
                ?? 0) >= 0
            && isPathInsideBackupRoot(journal.safetyBackupPath)
            && journalPathShapesValid(journal)

        var containerGone = false
        var safetyMissing = false
        if fieldsValid {
            switch PosixStat.lstat(path: journal.containerPath) {
            case .failure(let err):
                containerGone = (err.posixErrno == ENOENT)
            case .success(let st):
                containerGone = st.isDirectory
                    && (st.device != journal.containerDevice || st.inode != journal.containerInode)
            }
            if case .failure(let err) = PosixStat.lstat(path: journal.safetyBackupPath) {
                safetyMissing = (err.posixErrno == ENOENT)
            }
        }

        let fate = AppRestoreJournal.evaluateFate(
            fieldsValid: fieldsValid,
            containerGone: containerGone,
            safetyMissing: safetyMissing
        )

        switch fate {
        case .setAside:
            let aside = try? await journalStore.setAsideUnreadableJournal(reason: "Invalid active journal fields")
            return InterruptedRestoreRecoveryResult(
                foundJournal: true,
                fate: .setAside,
                recovered: false,
                bundleID: journal.bundleID,
                instanceID: journal.instanceID,
                safetyBackupPath: journal.safetyBackupPath,
                setAsideJournalPath: aside?.path,
                journalCleared: aside != nil,
                message: "Invalid restore journal set aside; safety backup retained."
            )

        case .closeNoContainer:
            try await journalStore.removeActiveRestoreJournal()
            return InterruptedRestoreRecoveryResult(
                foundJournal: true,
                fate: .closeNoContainer,
                recovered: false,
                bundleID: journal.bundleID,
                instanceID: journal.instanceID,
                safetyBackupPath: journal.safetyBackupPath,
                journalCleared: true,
                message: "Closed interrupted restore journal because container was removed or replaced; safety backup preserved."
            )

        case .closeNoSafety:
            try await journalStore.removeActiveRestoreJournal()
            return InterruptedRestoreRecoveryResult(
                foundJournal: true,
                fate: .closeNoSafety,
                recovered: false,
                bundleID: journal.bundleID,
                instanceID: journal.instanceID,
                safetyBackupPath: journal.safetyBackupPath,
                journalCleared: true,
                message: "Closed interrupted restore journal because safety backup no longer exists."
            )

        case .recover:
            // Stage 66: a safety backup that omitted live
            // specials recovers without them; say so.
            // Stage 67: the raw group safety copies have
            // no manifest — their count rides the journal.
            // Stage 68: both counts are persisted fields
            // validated only as non-negative; a forged
            // journal/manifest pair near Int.max trapped
            // this addition and crashed every recovery
            // attempt, leaving the journal active forever.
            // Saturate instead of trapping or refusing a
            // recovery over a count.
            let safetySkipped = Self.saturatingSum(
                (try? importer
                    .loadAndValidateNativeManifest(
                        at: URL(fileURLWithPath:
                            journal.safetyBackupPath),
                        expectedBundleID: journal.bundleID,
                        expectedInstanceID: journal.instanceID,
                        verifyContentHashes: false))?
                    .skippedSpecialFiles ?? 0,
                journal.groupSafetySkippedSpecialFiles
                    ?? 0)
            try rollbackContainerAndGroups(from: journal)
            journal.state = .committed
            journal.updatedAt = Date()
            _ = try await journalStore.saveRestoreJournal(journal)
            try await journalStore.removeActiveRestoreJournal()

            if let versionLedger {
                let asset = Asset(
                    id: journal.assetID,
                    instanceID: journal.instanceID,
                    kind: .container,
                    logicalKey: journal.bundleID
                )
                _ = try await versionLedger.recordVersion(
                    asset: asset,
                    relativePath: journal.containerPath,
                    direction: .recoveryCommit,
                    taskID: journal.taskID,
                    note: "Recovered interrupted restore of \(journal.bundleID) from safety backup",
                    entries: [
                        VersionEntry(
                            relativePath: journal.containerPath,
                            existed: true,
                            blobDigest: nil,
                            bytes: 0
                        )
                    ],
                    pinned: false
                )
            }
            try await syncWriteJournal(journal, phase: .failed, backupVersionID: UUID())

            return InterruptedRestoreRecoveryResult(
                foundJournal: true,
                fate: .recover,
                recovered: true,
                bundleID: journal.bundleID,
                instanceID: journal.instanceID,
                safetyBackupPath: journal.safetyBackupPath,
                journalCleared: true,
                message: "Recovered interrupted restore of \(journal.bundleID) from safety backup."
                    + (safetySkipped > 0
                        ? " \(safetySkipped) special file(s) omitted from the safety backup could not be recovered."
                        : "")
            )
        }
    }

    // MARK: - Internal Helpers

    /// Stage 48: Osmium's own container holds the backup
    /// root, staging and the restore journal under
    /// Library/Application Support. Restoring into it
    /// purged/overwrote the safety backup and journal
    /// mid-restore, destroying the rollback it claimed to
    /// have. Refuse any target that contains that state.
    private func refuseTargetContainingOwnState(
        canonicalTarget: String
    ) throws {
        let target = canonicalTarget.lowercased()
        for stateRoot in [backupRootURL.path,
                          stagingParentURL.path] {
            let state = AppPathSafety.canonicalPath(
                stateRoot).lowercased()
            // Both directions (stage 49): a target inside
            // the backup/staging root purges safety state
            // from within just as surely as a target
            // containing it.
            if state == target
                || state.hasPrefix(target + "/")
                || target.hasPrefix(state + "/") {
                throw AppEngineError
                    .containerIdentityMismatch(
                        "Restore target contains Osmium's own backup/journal state and cannot be restored into.")
            }
        }
    }

    private func assertJournalAllowsNewRestore() async throws {
        let existing: AppRestoreJournal?
        do {
            existing = try await journalStore.loadActiveRestoreJournal()
        } catch {
            throw AppEngineError.restoreJournalUnknownState
        }
        guard let existing else { return }
        switch existing.state {
        case .active:
            throw AppEngineError.restoreJournalActive("\(existing.bundleID) (\(existing.instanceID))")
        case .unknown:
            throw AppEngineError.restoreJournalUnknownState
        case .committed:
            try await journalStore.removeActiveRestoreJournal()
        }
    }

    private func applyPart(
        from srcPartPath: String,
        to dstPartPath: String,
        rootPath: String?,
        mergeSemantics: BackupMergeSemantics,
        protectedEntries: Set<String>
    ) throws {
        // Stage 47: createDirectory(withIntermediateDirectories:)
        // followed a symlinked part/group component and
        // wrote the restore into its target. A part below a
        // known root replaces a symlinked component with the
        // real directory; a group root itself must already
        // be (or become) a real directory, never a link.
        if let rootPath, rootPath != dstPartPath {
            try SafeTreeOperations.ensureStandardSubdirectory(
                rootPath: rootPath,
                relativePath: (dstPartPath as NSString)
                    .lastPathComponent)
        } else {
            try SafeTreeOperations.ensureDestinationRoot(
                atPath: dstPartPath)
        }

        switch mergeSemantics {
        case .preserveExtra:
            try SafeTreeOperations.copyDirectoryContents(
                from: srcPartPath,
                to: dstPartPath,
                protectedTopLevel: protectedEntries,
                overwriteExisting: true
            )

        case .replaceParts, .exactRestore:
            let purgeOutcome = try SafeTreeOperations.purgeDirectoryContents(
                at: dstPartPath,
                protectedTopLevel: protectedEntries
            )
            guard purgeOutcome.failedPaths.isEmpty else {
                throw AppEngineError.ioFailed(
                    "Failed to purge \(dstPartPath): \(purgeOutcome.failedPaths.joined(separator: ", "))"
                )
            }
            try SafeTreeOperations.copyDirectoryContents(
                from: srcPartPath,
                to: dstPartPath,
                protectedTopLevel: protectedEntries,
                overwriteExisting: true
            )
        }
    }

    /// Discovery-root shapes for every journal path that
    /// reaches a purge/copy (stage 48), bound to the
    /// journal's bundle/group identifiers and anchored to
    /// discovery containers (stage 49: shape alone let a
    /// forged journal purge a victim container under a
    /// discovery root).
    private func journalPathShapesValid(
        _ journal: AppRestoreJournal
    ) -> Bool {
        guard resolver.isValidJournalContainer(
            path: journal.containerPath,
            bundleID: journal.bundleID,
            isGroup: journal.isGroup,
            isLiveContainer: journal.isLiveContainer)
        else { return false }
        for (groupID, safetyPath) in journal.groupSafetyPaths {
            guard let target = journal.groupTargetPaths[groupID],
                  AppPathSafety.isGroupID(groupID),
                  isPathInsideBackupRoot(safetyPath),
                  !isPathInsideBackupRoot(target),
                  resolver.isValidJournalGroupTarget(
                    path: target, groupID: groupID,
                    bundleID: journal.bundleID,
                    containerPath: journal.containerPath,
                    isLiveContainer: journal.isLiveContainer)
            else { return false }
        }
        return journal.groupTargetPaths.keys.allSatisfy {
            journal.groupSafetyPaths[$0] != nil
        }
    }

    private func rollbackContainerAndGroups(from journal: AppRestoreJournal) throws {
        // Stage 48: journal paths reach purge/copy here; a
        // forged journal could point the container/group
        // targets at any writable directory (identity pin
        // and safety manifest only bind the journal to
        // itself). Shapes must match discovery roots before
        // anything mutates.
        guard journalPathShapesValid(journal),
              isPathInsideBackupRoot(journal.safetyBackupPath)
        else {
            throw AppEngineError.containerIdentityMismatch(
                "Restore journal paths are invalid.")
        }
        // Re-verify container identity before mutating.
        guard case .success(let st) = PosixStat.lstat(path: journal.containerPath),
              st.isDirectory,
              st.device == journal.containerDevice,
              st.inode == journal.containerInode else {
            throw AppEngineError.containerIdentityMismatch("Container identity changed before rollback")
        }

        let safetyURL = URL(fileURLWithPath: journal.safetyBackupPath)
        let safetyManifest = try importer.loadAndValidateNativeManifest(
            at: safetyURL,
            expectedBundleID: journal.bundleID,
            expectedInstanceID: journal.instanceID
        )

        let protectedEntries: Set<String> = journal.isLiveContainer
            ? [AppPathSafety.containerMetadataFileName, "StoreKit", "SystemData", "tmp", "LCContainerInfo.plist", "LCAppGroup"]
            : [AppPathSafety.containerMetadataFileName, "StoreKit", "SystemData"]

        let allowedParts = AppPathSafety.backupParts(for: journal.bundleID)
        for part in allowedParts {
            let dstPartPath = journal.isGroup
                ? journal.containerPath
                : (journal.containerPath as NSString).appendingPathComponent(part)
            if safetyManifest.parts.contains(part) {
                let savedPartPath = safetyURL.appendingPathComponent(part, isDirectory: true).path
                try applyPart(
                    from: savedPartPath,
                    to: dstPartPath,
                    rootPath: journal.containerPath,
                    mergeSemantics: .replaceParts,
                    protectedEntries: protectedEntries
                )
            } else {
                let purgeOutcome = try SafeTreeOperations.purgeDirectoryContents(
                    at: dstPartPath,
                    protectedTopLevel: protectedEntries
                )
                guard purgeOutcome.failedPaths.isEmpty else {
                    throw AppEngineError.ioFailed(
                        "Failed to purge \(dstPartPath) during rollback: \(purgeOutcome.failedPaths.joined(separator: ", "))"
                    )
                }
            }
        }

        // Roll back any App Groups that had safety copies.
        for (groupID, safetyGroupPath) in journal.groupSafetyPaths {
            guard let targetGroupPath = journal.groupTargetPaths[groupID] else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(groupID) has no target path for rollback."
                )
            }
            // Stage 47: journal group paths reach purge/copy
            // on rollback; the safety copy must live inside
            // the backup root and the target must not be a
            // symlinked path or inside the backup root.
            guard AppPathSafety.isGroupID(groupID),
                  isPathInsideBackupRoot(safetyGroupPath),
                  !isPathInsideBackupRoot(targetGroupPath),
                  resolver.isValidJournalGroupTarget(
                    path: targetGroupPath, groupID: groupID,
                    bundleID: journal.bundleID,
                    containerPath: journal.containerPath,
                    isLiveContainer: journal.isLiveContainer),
                  AppPathSafety.hasNoSymlinkAncestry(
                    targetGroupPath,
                    allowMissingFinal: true) else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(groupID) rollback paths are invalid.")
            }
            let savedGroupContent = (safetyGroupPath as NSString).appendingPathComponent(AppPathSafety.groupBackupPartName)
            // Stage 41: a missing safety copy is a failed
            // rollback, never a skipped group reported clean.
            guard FileManager.default.fileExists(atPath: savedGroupContent) else {
                throw AppEngineError.restoreTargetNotFound(
                    "App Group \(groupID) safety backup is missing.")
            }
            try applyPart(
                from: savedGroupContent,
                to: targetGroupPath,
                rootPath: nil,
                mergeSemantics: .replaceParts,
                protectedEntries: [AppPathSafety.containerMetadataFileName]
            )
        }
    }

    private func createRawGroupSafetyBackup(groupInstance: AppInstance, in backupRoot: URL) async throws -> (url: URL, skippedSpecialFiles: Int) {
        let fm = FileManager.default
        let dir = BackupImporter.isolatedBackupDirectory(root: backupRoot, instance: groupInstance)
            .appendingPathComponent("group-safety-\(UUID().uuidString)", isDirectory: true)
        let partDir = dir.appendingPathComponent(AppPathSafety.groupBackupPartName, isDirectory: true)
        do {
            try fm.createDirectory(at: partDir, withIntermediateDirectories: true)
            let skipped = try SafeTreeOperations
                .copyDirectoryContents(
                    from: groupInstance.dataContainerPath,
                    to: partDir.path,
                    protectedTopLevel: [AppPathSafety.containerMetadataFileName]
                )
            return (dir, skipped)
        } catch {
            // No partial safety copy left behind (stage 42).
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    /// Empty safety backup for a group container that does
    /// not exist yet (stage 41): same layout as the raw
    /// safety backup with an empty Group part, so rollback
    /// purges whatever the restore created there.
    private func createEmptyGroupSafetyBackup(
        groupInstance: AppInstance, in backupRoot: URL
    ) throws -> URL {
        let dir = BackupImporter.isolatedBackupDirectory(
            root: backupRoot, instance: groupInstance)
            .appendingPathComponent(
                "group-safety-\(UUID().uuidString)",
                isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(
                    AppPathSafety.groupBackupPartName,
                    isDirectory: true),
                withIntermediateDirectories: true)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        return dir
    }

    private func computeCombinedDiff(
        staged: StagedBackupPayload,
        target: AppInstance,
        partsToPurge: [String],
        cancellation: AppCancellationToken?
    ) throws -> BackupDiffSummary {
        var added: [String] = []
        var modified: [String] = []
        var removed: [String] = []
        var unreadable: [String] = []

        for part in staged.restoredParts {
            guard let recorded = staged.partListings[part] else { continue }
            let livePath = target.isGroupContainer
                ? target.dataContainerPath
                : (target.dataContainerPath as NSString).appendingPathComponent(part)
            let diff = try TreeSignatureEngine.compareBackupListing(
                recorded,
                withLiveTree: livePath,
                cancellation: cancellation
            )
            let prefix: (String) -> String = { rel in target.isGroupContainer ? rel : "\(part)/\(rel)" }
            added.append(contentsOf: diff.added.map(prefix))
            modified.append(contentsOf: diff.modified.map(prefix))
            removed.append(contentsOf: diff.removed.map(prefix))
            unreadable.append(contentsOf: diff.unreadable.map(prefix))
        }

        for part in partsToPurge {
            let livePath = (target.dataContainerPath as NSString).appendingPathComponent(part)
            if FileManager.default.fileExists(atPath: livePath) {
                let diff = try TreeSignatureEngine.compareBackupListing(
                    [:],
                    withLiveTree: livePath,
                    cancellation: cancellation
                )
                removed.append(contentsOf: diff.removed.map { "\(part)/\($0)" })
            }
        }

        return BackupDiffSummary(
            added: added.sorted(),
            modified: modified.sorted(),
            removed: removed.sorted(),
            unreadable: unreadable.sorted()
        )
    }

    /// Sum of two non-negative persisted counts, saturated
    /// at Int.max (stage 68, see recovery): forged counts
    /// must not trap the addition.
    private static func saturatingSum(
        _ a: Int, _ b: Int
    ) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int.max : sum
    }

    private func isPathInsideBackupRoot(_ path: String) -> Bool {
        let canonicalRoot = AppPathSafety.canonicalPath(backupRootURL.path)
        let canonicalTarget = AppPathSafety.canonicalPath(path)
        return canonicalTarget.lowercased().hasPrefix(canonicalRoot.lowercased() + "/")
    }

    private func inspectDirectoryIdentity(at path: String) -> ContainerFileIdentity? {
        guard case .success(let st) = PosixStat.lstat(path: path), st.isDirectory else { return nil }
        return ContainerFileIdentity(
            device: st.device,
            inode: st.inode,
            mode: st.fileType,
            canonicalPath: AppPathSafety.canonicalPath(path)
        )
    }

    private func syncWriteJournal(
        _ journal: AppRestoreJournal,
        phase: TransactionPhase,
        backupVersionID: UUID
    ) async throws {
        let writeTx = WriteTransactionJournal(
            id: journal.transactionID,
            taskID: journal.taskID,
            assetID: journal.assetID,
            relativePath: journal.containerPath,
            phase: phase,
            beforeExisted: true,
            beforeHash: nil,
            beforeBytes: 0,
            afterExisted: true,
            afterHash: nil,
            afterBytes: 0,
            backupVersionID: backupVersionID,
            backupBlobDigest: nil,
            targetBlobDigest: nil
        )
        try await journalStore.syncWriteTransaction(writeTx)
    }
}
