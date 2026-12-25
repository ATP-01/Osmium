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

        let descriptors = try importer.inspectBackup(at: backupURL)
        guard descriptors.indices.contains(descriptorIndex) else {
            throw AppEngineError.unsupportedArchiveFormat("No backup descriptor found at index \(descriptorIndex)")
        }
        let descriptor = descriptors[descriptorIndex]
        guard descriptor.bundleID == target.bundleID else {
            throw AppEngineError.instanceIsolationViolation(expected: target.bundleID, actual: descriptor.bundleID)
        }

        let effectiveMerge = mergeSemantics ?? descriptor.defaultMergeSemantics
        let allowedParts = AppPathSafety.backupParts(for: target.bundleID)
        let partsToRestore = allowedParts.filter { descriptor.parts.contains($0) }
        guard !partsToRestore.isEmpty else {
            throw AppEngineError.missingBackupParts("Backup contains no restorable parts for \(target.bundleID)")
        }

        let partsToPurge: [String]
        if effectiveMerge == .exactRestore && !descriptor.format.isImportedFormat {
            partsToPurge = allowedParts.filter { !partsToRestore.contains($0) }
        } else {
            partsToPurge = []
        }

        let requestedGroups = includeGroups ?? descriptor.groups
        let groupsToRestore = requestedGroups.filter { target.appGroupPaths[$0] != nil }.sorted()

        var diff: BackupDiffSummary?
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

        let backupURL = URL(fileURLWithPath: plan.backupSourcePath)
        let descriptors = try importer.inspectBackup(at: backupURL)
        guard descriptors.indices.contains(descriptorIndex) else {
            throw AppEngineError.unsupportedArchiveFormat("Backup descriptor missing at \(plan.backupSourcePath)")
        }
        let descriptor = descriptors[descriptorIndex]
        guard descriptor.bundleID == plan.target.bundleID else {
            throw AppEngineError.instanceIsolationViolation(expected: plan.target.bundleID, actual: descriptor.bundleID)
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
        var groupTargetPaths: [String: String] = [:]
        for groupID in plan.groupsToRestore {
            guard let targetGroupPath = plan.target.appGroupPaths[groupID] else { continue }
            groupTargetPaths[groupID] = targetGroupPath
            if fm.fileExists(atPath: targetGroupPath) {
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
                let groupSafety = try await createRawGroupSafetyBackup(
                    groupInstance: groupInstance,
                    in: backupRootURL
                )
                groupSafetyPaths[groupID] = groupSafety.path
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
            groupTargetPaths: groupTargetPaths
        )

        do {
            _ = try await journalStore.saveRestoreJournal(journal)
            try await syncWriteJournal(journal, phase: .writing, backupVersionID: safetyOutcome.versionRecord?.id ?? UUID())
        } catch {
            try? fm.removeItem(at: safetyURL)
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
                    mergeSemantics: plan.mergeSemantics,
                    protectedEntries: plan.protectedEntries
                )
                restoredParts.append(part)

                if index == 0 {
                    try await faultHook?.shouldInterrupt(at: .afterFirstPartRestoredBeforeCommit)
                }
            }

            // Purge absent parts ONLY for exactRestore on native full backups.
            for part in plan.partsToPurge {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                _ = try resolver.validateInstance(plan.target)
                let dstPartPath = (verifiedIdentity.canonicalPath as NSString).appendingPathComponent(part)
                let purgeOutcome = try SafeTreeOperations.purgeDirectoryContents(
                    at: dstPartPath,
                    protectedTopLevel: plan.protectedEntries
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
                let dirPath = (verifiedIdentity.canonicalPath as NSString).appendingPathComponent(dir)
                try fm.createDirectory(atPath: dirPath, withIntermediateDirectories: true)
            }

            // Restore selected App Groups strictly into the target instance's isolated group paths.
            for groupID in plan.groupsToRestore {
                guard let stagedGroupURL = staged.groupStagingRoots[groupID],
                      let targetGroupPath = plan.target.appGroupPaths[groupID] else {
                    // A planned group with no staged copy or no target
                    // path is a mismatched restore, not a silent skip.
                    throw AppEngineError.restoreTargetNotFound(
                        "App Group \(groupID) has no staged copy or target path."
                    )
                }
                try fm.createDirectory(atPath: targetGroupPath, withIntermediateDirectories: true)
                try applyPart(
                    from: stagedGroupURL.path,
                    to: targetGroupPath,
                    mergeSemantics: plan.mergeSemantics,
                    protectedEntries: [AppPathSafety.containerMetadataFileName]
                )
                for dir in ["Library/Caches", "Library/Preferences"] {
                    try fm.createDirectory(
                        atPath: (targetGroupPath as NSString).appendingPathComponent(dir),
                        withIntermediateDirectories: true
                    )
                }
                restoredGroups.append(groupID)
            }

            // Final identity verification before committing journal.
            _ = try resolver.validateInstance(plan.target)

            try await faultHook?.shouldInterrupt(at: .onCommitJournal)

            // 5. Commit journal (point of no return).
            journal.state = .committed
            journal.updatedAt = Date()
            _ = try await journalStore.saveRestoreJournal(journal)
            try await syncWriteJournal(journal, phase: .completed, backupVersionID: safetyOutcome.versionRecord?.id ?? UUID())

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
            }

            var journalCleared = false
            do {
                try await journalStore.removeActiveRestoreJournal()
                journalCleared = true
            } catch {
                journalCleared = false
            }

            var safetyKept = true
            if !plan.keepSafetyBackupAfterSuccess && journalCleared {
                try? fm.removeItem(at: safetyURL)
                for gSafety in groupSafetyPaths.values {
                    try? fm.removeItem(atPath: gSafety)
                }
                safetyKept = false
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
                warnings: staged.warnings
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
            && !journal.containerPath.isEmpty
            && !journal.safetyBackupPath.isEmpty
            && !journal.backupPath.isEmpty
            && journal.containerDevice > 0
            && journal.containerInode > 0
            && isPathInsideBackupRoot(journal.safetyBackupPath)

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
            )
        }
    }

    // MARK: - Internal Helpers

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
        mergeSemantics: BackupMergeSemantics,
        protectedEntries: Set<String>
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: dstPartPath, withIntermediateDirectories: true)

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

    private func rollbackContainerAndGroups(from journal: AppRestoreJournal) throws {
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
            let savedGroupContent = (safetyGroupPath as NSString).appendingPathComponent(AppPathSafety.groupBackupPartName)
            guard FileManager.default.fileExists(atPath: savedGroupContent) else { continue }
            try applyPart(
                from: savedGroupContent,
                to: targetGroupPath,
                mergeSemantics: .replaceParts,
                protectedEntries: [AppPathSafety.containerMetadataFileName]
            )
        }
    }

    private func createRawGroupSafetyBackup(groupInstance: AppInstance, in backupRoot: URL) async throws -> URL {
        let fm = FileManager.default
        let dir = BackupImporter.isolatedBackupDirectory(root: backupRoot, instance: groupInstance)
            .appendingPathComponent("group-safety-\(UUID().uuidString)", isDirectory: true)
        let partDir = dir.appendingPathComponent(AppPathSafety.groupBackupPartName, isDirectory: true)
        try fm.createDirectory(at: partDir, withIntermediateDirectories: true)
        try SafeTreeOperations.copyDirectoryContents(
            from: groupInstance.dataContainerPath,
            to: partDir.path,
            protectedTopLevel: [AppPathSafety.containerMetadataFileName]
        )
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

    private func isPathInsideBackupRoot(_ path: String) -> Bool {
        let canonicalRoot = AppPathSafety.canonicalPath(backupRootURL.path)
        let canonicalTarget = AppPathSafety.canonicalPath(path)
        return canonicalTarget.hasPrefix(canonicalRoot + "/")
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
