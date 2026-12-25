import Foundation

public final class TransactionRecoveryUseCase: Sendable {
    private let fileSystem: any WorkspaceFileSystemProtocol
    private let blobStore: any BlobStoreProtocol
    private let versionStore: any VersionStoreProtocol
    private let taskStore: any TaskStoreProtocol
    private let journalStore: any JournalStoreProtocol
    private let coordinator: TaskCoordinator

    public init(
        fileSystem: any WorkspaceFileSystemProtocol,
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        taskStore: any TaskStoreProtocol,
        journalStore: any JournalStoreProtocol,
        coordinator: TaskCoordinator
    ) {
        self.fileSystem = fileSystem
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.taskStore = taskStore
        self.journalStore = journalStore
        self.coordinator = coordinator
    }

    public func scanAndRecover() async throws -> RecoveryScanReport {
        let incomplete = try await journalStore.incompleteJournals()
        var autoCompleted: [UUID] = []
        var autoRolledBack: [UUID] = []
        var blocked: [WriteTransactionJournal] = []

        for existing in incomplete {
            if existing.needsManualResolution {
                blocked.append(existing)
                continue
            }

            // Journals for privileged/module targets cannot be recovered
            // through the local workspace file system: their relativePath
            // is not a local file. Isolate them as blocked instead of
            // letting one throw and abort recovery of everything else.
            guard Self.isLocalScope(existing) else {
                var journal = existing
                journal.needsManualResolution = true
                journal.recoveryDiagnosis = .nonLocalScope
                journal.errorMessage = "This transaction targets a location generic recovery cannot access. Resolve it from its module, or acknowledge it here to unblock the asset."
                journal.updatedAt = Date()
                try? await journalStore.save(journal)
                blocked.append(journal)
                continue
            }

            // Per-item isolation: one journal's failure must not abort
            // recovery of the remaining journals.
            do {
                let outcome = try await coordinator.withAssetLock(for: existing.assetID) { [self] in
                    try await self.recoverSingleTransaction(existing)
                }

                switch outcome {
                case .completed(let updatedJournal):
                    autoCompleted.append(updatedJournal.id)
                case .rolledBack(let updatedJournal):
                    autoRolledBack.append(updatedJournal.id)
                case .blocked(let updatedJournal):
                    blocked.append(updatedJournal)
                }
            } catch {
                var journal = existing
                journal.needsManualResolution = true
                journal.errorMessage = "Recovery failed: \(error.localizedDescription)"
                journal.updatedAt = Date()
                try? await journalStore.save(journal)
                blocked.append(journal)
            }
        }

        // Include any already-blocked journals whose phase may have been marked separately.
        let allBlocked = try await journalStore.blockedJournals()
        var seenBlockedIDs = Set(blocked.map(\.id))
        for item in allBlocked where !seenBlockedIDs.contains(item.id) {
            seenBlockedIDs.insert(item.id)
            blocked.append(item)
        }

        return RecoveryScanReport(
            scannedCount: incomplete.count,
            autoCompletedIDs: autoCompleted,
            autoRolledBackIDs: autoRolledBack,
            blockedForManualResolution: blocked
        )
    }

    /// Only Documents and write-validation journals name a file the
    /// local workspace can snapshot/restore.
    static func isLocalScope(_ journal: WriteTransactionJournal) -> Bool {
        guard journal.assetID.hasPrefix("documents:")
                || journal.assetID.hasPrefix("write-validation:")
        else { return false }
        let path = journal.relativePath
        return !path.isEmpty && !path.hasPrefix("/")
            && !path.split(separator: "/").contains("..")
    }

    public func resolveManually(
        transactionID: UUID,
        choice: ManualRecoveryChoice
    ) async throws -> WriteTransactionJournal {
        guard let initialJournal = try await journalStore.journal(id: transactionID) else {
            throw OsmiumError.transactionNotFound(transactionID)
        }
        guard initialJournal.needsManualResolution else {
            throw OsmiumError.transactionNotBlocked(transactionID)
        }

        if !Self.isLocalScope(initialJournal) {
            // Generic recovery cannot read or restore this target.
            // Force-restore is refused honestly; keep-external is an
            // explicit user acknowledgement that unblocks the asset
            // without claiming the file state was verified.
            guard choice == .keepExternal else {
                throw OsmiumError.ioFailed(
                    "Generic recovery cannot restore this target; restore it from its module instead."
                )
            }
            var journal = initialJournal
            journal.needsManualResolution = false
            journal.phase = .failed
            journal.errorMessage = "Resolved manually: acknowledged without generic recovery access to the target."
            journal.updatedAt = Date()
            try await journalStore.save(journal)
            await updateLinkedTask(
                taskID: journal.taskID,
                state: .failed,
                resultVersionID: nil,
                errorSummary: journal.errorMessage
            )
            return journal
        }

        let targetAssetID = initialJournal.assetID
        return try await coordinator.withAssetLock(for: targetAssetID) { [self] in
            var mutableJournal = initialJournal
            if let staged = mutableJournal.stagedRelativePath {
                await self.fileSystem.removeStagedFile(stagedRelativePath: staged)
                mutableJournal.stagedRelativePath = nil
            }

            let currentSnapshot = try await self.fileSystem.snapshot(relativePath: mutableJournal.relativePath)
            let existingVersions = try await self.versionStore.versions(for: mutableJournal.assetID)
            let parentID = existingVersions.first?.id

            var currentBlobDigest: String? = nil
            if currentSnapshot.existed,
               let currentBytes = try await self.fileSystem.readFileData(relativePath: mutableJournal.relativePath) {
                let blob = try await self.blobStore.store(data: currentBytes)
                currentBlobDigest = blob.digest
            }

            switch choice {
            case .keepExternal:
                let manifest = VersionManifest(
                    versionID: UUID(),
                    assetID: mutableJournal.assetID,
                    parentVersionID: parentID,
                    direction: .manualResolution,
                    taskID: mutableJournal.taskID,
                    note: "Kept external file state",
                    entries: [
                        VersionEntry(
                            relativePath: mutableJournal.relativePath,
                            existed: currentSnapshot.existed,
                            blobDigest: currentBlobDigest,
                            bytes: currentSnapshot.bytes
                        )
                    ]
                )
                let saved = try await self.versionStore.save(
                    manifest: manifest,
                    relativePath: mutableJournal.relativePath,
                    pinned: false
                )

                mutableJournal.needsManualResolution = false
                mutableJournal.phase = .failed
                mutableJournal.errorMessage = "Resolved manually: kept external modification."
                mutableJournal.updatedAt = Date()
                try await self.journalStore.save(mutableJournal)
                await self.updateLinkedTask(
                    taskID: mutableJournal.taskID,
                    state: .failed,
                    resultVersionID: saved.id,
                    errorSummary: mutableJournal.errorMessage
                )
                return mutableJournal

            case .forceRestoreBackup:
                // Back up external state first so nothing is lost.
                let externalBackupManifest = VersionManifest(
                    versionID: UUID(),
                    assetID: mutableJournal.assetID,
                    parentVersionID: parentID,
                    direction: .preRestoreBackup,
                    taskID: mutableJournal.taskID,
                    note: "External state backed up before force restore",
                    entries: [
                        VersionEntry(
                            relativePath: mutableJournal.relativePath,
                            existed: currentSnapshot.existed,
                            blobDigest: currentBlobDigest,
                            bytes: currentSnapshot.bytes
                        )
                    ]
                )
                let externalBackup = try await self.versionStore.save(
                    manifest: externalBackupManifest,
                    relativePath: mutableJournal.relativePath,
                    pinned: false
                )

                try await self.restoreToBeforeState(journal: mutableJournal)

                let restoredManifest = VersionManifest(
                    versionID: UUID(),
                    assetID: mutableJournal.assetID,
                    parentVersionID: externalBackup.id,
                    direction: .restoreCommit,
                    taskID: mutableJournal.taskID,
                    note: "Restored backup after external modification",
                    entries: [
                        VersionEntry(
                            relativePath: mutableJournal.relativePath,
                            existed: mutableJournal.beforeExisted,
                            blobDigest: mutableJournal.backupBlobDigest,
                            bytes: mutableJournal.beforeBytes
                        )
                    ]
                )
                let restoredVersion = try await self.versionStore.save(
                    manifest: restoredManifest,
                    relativePath: mutableJournal.relativePath,
                    pinned: false
                )

                mutableJournal.needsManualResolution = false
                mutableJournal.phase = .failed
                mutableJournal.errorMessage = "Resolved manually: restored pre-transaction backup."
                mutableJournal.updatedAt = Date()
                try await self.journalStore.save(mutableJournal)
                await self.updateLinkedTask(
                    taskID: mutableJournal.taskID,
                    state: .failed,
                    resultVersionID: restoredVersion.id,
                    errorSummary: mutableJournal.errorMessage
                )
                return mutableJournal
            }
        }
    }

    private enum SingleRecoveryOutcome: Sendable {
        case completed(WriteTransactionJournal)
        case rolledBack(WriteTransactionJournal)
        case blocked(WriteTransactionJournal)
    }

    private func recoverSingleTransaction(_ input: WriteTransactionJournal) async throws -> SingleRecoveryOutcome {
        var journal = input
        let current = try await fileSystem.snapshot(relativePath: journal.relativePath)
        journal.observedExistedAtRecovery = current.existed
        journal.observedHashAtRecovery = current.sha256

        if let staged = journal.stagedRelativePath {
            await fileSystem.removeStagedFile(stagedRelativePath: staged)
            journal.stagedRelativePath = nil
        }

        if journal.phase == .rollingBack {
            if journal.matchesBefore(current) {
                journal.phase = .failed
                journal.recoveryDiagnosis = .untouched
                journal.errorMessage = journal.errorMessage ?? "Interrupted rollback already restored original state."
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                await updateLinkedTask(
                    taskID: journal.taskID,
                    state: .failed,
                    resultVersionID: nil,
                    errorSummary: journal.errorMessage
                )
                return .rolledBack(journal)
            } else if journal.matchesAfter(current) {
                try await restoreToBeforeState(journal: journal)
                journal.phase = .failed
                journal.recoveryDiagnosis = .untouched
                journal.errorMessage = "Completed interrupted rollback and verified original state."
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                await updateLinkedTask(
                    taskID: journal.taskID,
                    state: .failed,
                    resultVersionID: nil,
                    errorSummary: journal.errorMessage
                )
                return .rolledBack(journal)
            } else {
                return try await markBlockedForExternalModification(&journal)
            }
        }

        // Phases: .prepared, .writing, .verifying
        // A .prepared transaction has not started replacement, so it must never auto-complete
        // even when before == after. Only transactions that entered .writing (with distinct target)
        // or .verifying may auto-complete when disk state matches after.
        let hasDistinctTarget =
            journal.beforeExisted != journal.afterExisted ||
            journal.beforeHash != journal.afterHash
        let canAutoComplete = journal.matchesAfter(current) && (
            journal.phase == .verifying ||
            (journal.phase == .writing && hasDistinctTarget)
        )

        if canAutoComplete {
            let committedVersionID = try await ensureCommittedVersionExists(for: journal)
            journal.phase = .completed
            journal.recoveryDiagnosis = .alreadyCommitted
            journal.updatedAt = Date()
            try await journalStore.save(journal)
            await updateLinkedTask(
                taskID: journal.taskID,
                state: .completed,
                resultVersionID: committedVersionID,
                errorSummary: nil
            )
            return .completed(journal)
        }

        if journal.matchesBefore(current) {
            journal.phase = .failed
            journal.recoveryDiagnosis = .untouched
            journal.errorMessage = journal.errorMessage ?? "Interrupted before replacement; original file verified intact."
            journal.updatedAt = Date()
            try await journalStore.save(journal)
            await updateLinkedTask(
                taskID: journal.taskID,
                state: .failed,
                resultVersionID: nil,
                errorSummary: journal.errorMessage
            )
            return .rolledBack(journal)
        }

        return try await markBlockedForExternalModification(&journal)
    }

    private func markBlockedForExternalModification(
        _ journal: inout WriteTransactionJournal
    ) async throws -> SingleRecoveryOutcome {
        journal.needsManualResolution = true
        journal.recoveryDiagnosis = .externalModification
        journal.errorMessage = "Target file changed externally during interrupted transaction; automatic overwrite blocked."
        journal.updatedAt = Date()
        try await journalStore.save(journal)
        await updateLinkedTask(
            taskID: journal.taskID,
            state: .blockedForManualResolution,
            resultVersionID: nil,
            errorSummary: journal.errorMessage
        )
        return .blocked(journal)
    }

    private func ensureCommittedVersionExists(for journal: WriteTransactionJournal) async throws -> UUID {
        let versions = try await versionStore.versions(for: journal.assetID)
        if let existing = versions.first(where: {
            $0.taskID == journal.taskID && (
                $0.direction == .postWriteCommit ||
                $0.direction == .restoreCommit ||
                $0.direction == .recoveryCommit
            )
        }) {
            return existing.id
        }

        var persistedDigest = journal.afterHash
        if journal.afterExisted, let digest = journal.afterHash {
            let blobOK = (try? await blobStore.verify(digest: digest)) ?? false
            if !blobOK, let diskData = try await fileSystem.readFileData(relativePath: journal.relativePath) {
                let savedBlob = try await blobStore.store(data: diskData)
                persistedDigest = savedBlob.digest
            }
        }

        let manifest = VersionManifest(
            versionID: UUID(),
            assetID: journal.assetID,
            parentVersionID: journal.backupVersionID,
            direction: .recoveryCommit,
            taskID: journal.taskID,
            note: "Verified and finalized during startup recovery",
            entries: [
                VersionEntry(
                    relativePath: journal.relativePath,
                    existed: journal.afterExisted,
                    blobDigest: persistedDigest,
                    bytes: journal.afterBytes
                )
            ]
        )
        let record = try await versionStore.save(
            manifest: manifest,
            relativePath: journal.relativePath,
            pinned: false
        )
        return record.id
    }

    private func restoreToBeforeState(journal: WriteTransactionJournal) async throws {
        if journal.beforeExisted {
            guard let digest = journal.backupBlobDigest else {
                throw OsmiumError.blobMissing(journal.backupVersionID.uuidString)
            }
            let backupData = try await blobStore.read(digest: digest)
            let staged = try await fileSystem.writeStagedFile(data: backupData, transactionID: journal.id)
            defer {
                Task { await fileSystem.removeStagedFile(stagedRelativePath: staged) }
            }
            try await fileSystem.atomicReplace(
                stagedRelativePath: staged,
                targetRelativePath: journal.relativePath
            )
            let reread = try await fileSystem.readFileData(relativePath: journal.relativePath)
            guard let reread else {
                throw OsmiumError.verificationExistenceMismatch(expectedExisted: true, actualExisted: false)
            }
            let actualHash = TextDiffEngine.sha256Hex(reread)
            guard actualHash == journal.beforeHash else {
                throw OsmiumError.verificationMismatch(expectedHash: journal.beforeHash, actualHash: actualHash)
            }
        } else {
            try await fileSystem.removeTargetFile(relativePath: journal.relativePath)
            let reread = try await fileSystem.readFileData(relativePath: journal.relativePath)
            guard reread == nil else {
                throw OsmiumError.verificationExistenceMismatch(expectedExisted: false, actualExisted: true)
            }
        }
    }

    private func updateLinkedTask(
        taskID: UUID,
        state: TaskState,
        resultVersionID: UUID?,
        errorSummary: String?
    ) async {
        guard var task = try? await taskStore.task(id: taskID) else { return }
        let now = Date()
        task.state = state
        task.updatedAt = now
        if state.isTerminal {
            task.completedAt = now
        }
        if let resultVersionID {
            task.resultVersionID = resultVersionID
        }
        task.errorSummary = errorSummary
        task.isCancellable = false
        try? await taskStore.save(task)
    }
}
