import Foundation

public struct LoadedValidationFile: Sendable, Hashable {
    public let relativePath: String
    public let asset: Asset
    public let text: String
    public let snapshot: FileSnapshot
    public let versions: [VersionRecord]
    public let blockedJournal: WriteTransactionJournal?
}

public final class WriteValidationUseCase: Sendable {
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

    public func validateFileName(_ name: String) throws -> String {
        _ = try fileSystem.validateRelativePath(name)
        return name
    }

    public func listFiles() async throws -> [WriteValidationFile] {
        let entries = try await fileSystem.listValidationFiles()
        let blockedList = try await journalStore.blockedJournals()
        let blockedAssetIDs = Set(blockedList.map(\.assetID))

        var files: [WriteValidationFile] = []
        files.reserveCapacity(entries.count)
        for entry in entries {
            let asset = Asset.validationFile(relativePath: entry.relativePath)
            let snapshot = try await fileSystem.snapshot(relativePath: entry.relativePath)
            let versions = try await versionStore.versions(for: asset.id)
            files.append(
                WriteValidationFile(
                    name: entry.relativePath,
                    relativePath: entry.relativePath,
                    assetID: asset.id,
                    bytes: snapshot.bytes,
                    modifiedAt: entry.modifiedAt,
                    sha256: snapshot.sha256 ?? "",
                    versionCount: versions.count,
                    isBlockedForRecovery: blockedAssetIDs.contains(asset.id)
                )
            )
        }
        return files
    }

    public func loadFile(relativePath: String) async throws -> LoadedValidationFile {
        _ = try fileSystem.validateRelativePath(relativePath)
        let asset = Asset.validationFile(relativePath: relativePath)
        let snapshot = try await fileSystem.snapshot(relativePath: relativePath)
        let data = try await fileSystem.readFileData(relativePath: relativePath)
        let text: String
        if let data {
            guard let decoded = String(data: data, encoding: .utf8) else {
                throw OsmiumError.encodingFailed
            }
            text = decoded
        } else {
            text = ""
        }
        let versions = try await versionStore.versions(for: asset.id)
        let blocked = try await journalStore.blockedJournal(for: asset.id)
        return LoadedValidationFile(
            relativePath: relativePath,
            asset: asset,
            text: text,
            snapshot: snapshot,
            versions: versions,
            blockedJournal: blocked
        )
    }

    public func previewDiff(relativePath: String, newText: String) async throws -> TextDiff {
        _ = try fileSystem.validateRelativePath(relativePath)
        let existingData = try await fileSystem.readFileData(relativePath: relativePath)
        let oldText: String?
        if let existingData {
            guard let decoded = String(data: existingData, encoding: .utf8) else {
                throw OsmiumError.encodingFailed
            }
            oldText = decoded
        } else {
            oldText = nil
        }
        return TextDiffEngine.diff(oldText: oldText, newText: newText)
    }

    public func currentSnapshot(relativePath: String) async throws -> FileSnapshot {
        _ = try fileSystem.validateRelativePath(relativePath)
        return try await fileSystem.snapshot(relativePath: relativePath)
    }

    public func versionContent(versionID: UUID) async throws -> Data? {
        guard let record = try await versionStore.version(id: versionID) else {
            throw OsmiumError.versionNotFound(versionID)
        }
        guard record.existed, let digest = record.contentDigest else {
            return nil
        }
        return try await blobStore.read(digest: digest)
    }

    public func writeFile(plan: WritePlan) async throws -> WriteReceipt {
        _ = try fileSystem.validateRelativePath(plan.relativePath)

        let newHash = TextDiffEngine.sha256Hex(plan.newContent)
        let planHash = TextDiffEngine.sha256Hex(
            "\(plan.asset.id)|\(plan.expectedBaseExisted)|\(plan.expectedBaseHash ?? "nil")|\(newHash)"
        )
        let stepNames = [
            "Precheck baseline",
            "Backup original",
            "Prepare journal",
            "Stage on volume",
            "Atomic replace",
            "Reread and verify SHA-256",
            "Commit version"
        ]

        return try await coordinator.runTask(
            idempotencyKey: plan.idempotencyKey,
            kind: .safeWrite,
            assetID: plan.asset.id,
            title: plan.relativePath,
            planHash: planHash,
            stepNames: stepNames,
            existingResultResolver: { [self] completedTask in
                try await self.reconstructReceipt(from: completedTask)
            },
            operation: { [self] taskID, reportStep, bindTransaction in
                let receipt = try await self.executeTransaction(
                    taskID: taskID,
                    asset: plan.asset,
                    relativePath: plan.relativePath,
                    expectedBase: (existed: plan.expectedBaseExisted, hash: plan.expectedBaseHash),
                    targetExisted: true,
                    targetContent: plan.newContent,
                    backupDirection: .preWriteBackup,
                    commitDirection: .postWriteCommit,
                    note: plan.note,
                    reportStep: reportStep,
                    bindTransaction: bindTransaction
                )
                return (receipt, receipt.committedVersionID)
            }
        )
    }

    public func restoreVersion(plan: RestorePlan) async throws -> WriteReceipt {
        _ = try fileSystem.validateRelativePath(plan.relativePath)

        guard let targetVersion = try await versionStore.version(id: plan.targetVersionID) else {
            throw OsmiumError.versionNotFound(plan.targetVersionID)
        }

        let targetContent: Data?
        if targetVersion.existed {
            guard let digest = targetVersion.contentDigest else {
                throw OsmiumError.blobMissing(targetVersion.id.uuidString)
            }
            targetContent = try await blobStore.read(digest: digest)
        } else {
            targetContent = nil
        }

        let planHash = TextDiffEngine.sha256Hex(
            "restore|\(plan.asset.id)|\(plan.expectedBaseExisted)|\(plan.expectedBaseHash ?? "nil")|\(plan.targetVersionID.uuidString)|\(targetVersion.contentDigest ?? "absent")"
        )
        let stepNames = [
            "Precheck baseline",
            "Backup current state",
            "Prepare journal",
            "Stage restore data",
            "Apply restore",
            "Reread and verify SHA-256",
            "Commit restored version"
        ]

        return try await coordinator.runTask(
            idempotencyKey: plan.idempotencyKey,
            kind: .restoreVersion,
            assetID: plan.asset.id,
            title: plan.relativePath,
            planHash: planHash,
            stepNames: stepNames,
            existingResultResolver: { [self] completedTask in
                try await self.reconstructReceipt(from: completedTask)
            },
            operation: { [self] taskID, reportStep, bindTransaction in
                let receipt = try await self.executeTransaction(
                    taskID: taskID,
                    asset: plan.asset,
                    relativePath: plan.relativePath,
                    expectedBase: (existed: plan.expectedBaseExisted, hash: plan.expectedBaseHash),
                    targetExisted: targetVersion.existed,
                    targetContent: targetContent,
                    backupDirection: .preRestoreBackup,
                    commitDirection: .restoreCommit,
                    note: "Restore \(targetVersion.id.uuidString.prefix(8))",
                    reportStep: reportStep,
                    bindTransaction: bindTransaction
                )
                return (receipt, receipt.committedVersionID)
            }
        )
    }

    private func reconstructReceipt(from completedTask: TaskRecord) async throws -> WriteReceipt? {
        guard let transactionID = completedTask.transactionID,
              let journal = try await journalStore.journal(id: transactionID),
              let committedVersionID = completedTask.resultVersionID
        else {
            return nil
        }
        return WriteReceipt(
            taskID: completedTask.id,
            transactionID: journal.id,
            backupVersionID: journal.backupVersionID,
            committedVersionID: committedVersionID,
            verifiedExisted: journal.afterExisted,
            verifiedHash: journal.afterHash,
            verifiedBytes: journal.afterBytes
        )
    }

    private func executeTransaction(
        taskID: UUID,
        asset: Asset,
        relativePath: String,
        expectedBase: (existed: Bool, hash: String?),
        targetExisted: Bool,
        targetContent: Data?,
        backupDirection: VersionDirection,
        commitDirection: VersionDirection,
        note: String?,
        reportStep: @escaping @Sendable (TaskStepUpdate) async -> Void,
        bindTransaction: @escaping @Sendable (UUID) async -> Void
    ) async throws -> WriteReceipt {
        // Step 0: Precheck & baseline verification
        await reportStep(TaskStepUpdate(sequence: 0, status: .running))
        try Task.checkCancellation()

        if let blocked = try await journalStore.blockedJournal(for: asset.id) {
            await reportStep(TaskStepUpdate(sequence: 0, status: .failed, detail: "Blocked by unresolved transaction"))
            throw OsmiumError.assetBlockedForRecovery(assetID: asset.id, transactionID: blocked.id)
        }

        let currentSnapshot = try await fileSystem.snapshot(relativePath: relativePath)
        guard currentSnapshot.existed == expectedBase.existed,
              currentSnapshot.sha256 == expectedBase.hash
        else {
            await reportStep(
                TaskStepUpdate(
                    sequence: 0,
                    status: .failed,
                    beforeHash: expectedBase.hash,
                    afterHash: currentSnapshot.sha256,
                    detail: "Baseline changed on disk"
                )
            )
            throw OsmiumError.baselineConflict(
                expectedHash: expectedBase.hash,
                actualHash: currentSnapshot.sha256
            )
        }
        await reportStep(
            TaskStepUpdate(
                sequence: 0,
                status: .completed,
                beforeHash: currentSnapshot.sha256
            )
        )

        // Step 1: Backup original (content or explicit absent state)
        await reportStep(TaskStepUpdate(sequence: 1, status: .running))
        try Task.checkCancellation()

        let existingVersions = try await versionStore.versions(for: asset.id)
        let parentVersionID = existingVersions.first?.id
        let isFirstBaseline = existingVersions.isEmpty

        var backupBlobDigest: String? = nil
        if currentSnapshot.existed {
            guard let existingBytes = try await fileSystem.readFileData(relativePath: relativePath) else {
                throw OsmiumError.baselineConflict(expectedHash: currentSnapshot.sha256, actualHash: nil)
            }
            let rereadHash = TextDiffEngine.sha256Hex(existingBytes)
            guard rereadHash == currentSnapshot.sha256 else {
                throw OsmiumError.baselineConflict(expectedHash: currentSnapshot.sha256, actualHash: rereadHash)
            }
            let blob = try await blobStore.store(data: existingBytes)
            backupBlobDigest = blob.digest
        }

        let targetBlobDigest: String?
        let targetBytes: Int64
        if targetExisted, let targetContent {
            let targetBlob = try await blobStore.store(data: targetContent)
            targetBlobDigest = targetBlob.digest
            targetBytes = targetBlob.bytes
        } else {
            targetBlobDigest = nil
            targetBytes = 0
        }

        let backupManifest = VersionManifest(
            versionID: UUID(),
            assetID: asset.id,
            parentVersionID: parentVersionID,
            direction: backupDirection,
            taskID: taskID,
            note: note,
            entries: [
                VersionEntry(
                    relativePath: relativePath,
                    existed: currentSnapshot.existed,
                    blobDigest: backupBlobDigest,
                    bytes: currentSnapshot.bytes
                )
            ]
        )
        let backupVersion = try await versionStore.save(
            manifest: backupManifest,
            relativePath: relativePath,
            pinned: isFirstBaseline
        )
        await reportStep(
            TaskStepUpdate(
                sequence: 1,
                status: .completed,
                beforeHash: backupBlobDigest
            )
        )

        // Step 2: Prepare durable journal (.prepared)
        await reportStep(TaskStepUpdate(sequence: 2, status: .running))
        try Task.checkCancellation()

        var journal = WriteTransactionJournal(
            taskID: taskID,
            assetID: asset.id,
            relativePath: relativePath,
            phase: .prepared,
            beforeExisted: currentSnapshot.existed,
            beforeHash: currentSnapshot.sha256,
            beforeBytes: currentSnapshot.bytes,
            afterExisted: targetExisted,
            afterHash: targetBlobDigest,
            afterBytes: targetBytes,
            backupVersionID: backupVersion.id,
            backupBlobDigest: backupBlobDigest,
            targetBlobDigest: targetBlobDigest
        )
        try await journalStore.save(journal)
        await bindTransaction(journal.id)
        await reportStep(
            TaskStepUpdate(
                sequence: 2,
                status: .completed,
                beforeHash: journal.beforeHash,
                afterHash: journal.afterHash
            )
        )

        var enteredMutationPhase = false

        do {
            // Step 3: Stage on same volume (if target should exist)
            await reportStep(TaskStepUpdate(sequence: 3, status: .running))
            try Task.checkCancellation()

            var stagedRelativePath: String? = nil
            if targetExisted, let targetContent, let expectedDigest = targetBlobDigest {
                let staged = try await fileSystem.writeStagedFile(data: targetContent, transactionID: journal.id)
                stagedRelativePath = staged
                journal.stagedRelativePath = staged
                journal.updatedAt = Date()
                try await journalStore.save(journal)

                let stagedCheck = try await fileSystem.verifyStagedFile(stagedRelativePath: staged)
                guard stagedCheck.sha256 == expectedDigest,
                      stagedCheck.bytes == targetBytes
                else {
                    throw OsmiumError.stagingVerificationFailed
                }
            }
            await reportStep(TaskStepUpdate(sequence: 3, status: .completed, afterHash: targetBlobDigest))

            // Step 4: Atomic replace or removal (.writing)
            await reportStep(TaskStepUpdate(sequence: 4, status: .running))
            try Task.checkCancellation()

            journal.phase = .writing
            journal.updatedAt = Date()
            try await journalStore.save(journal)
            enteredMutationPhase = true

            if targetExisted, let stagedRelativePath {
                try await fileSystem.atomicReplace(
                    stagedRelativePath: stagedRelativePath,
                    targetRelativePath: relativePath
                )
            } else {
                try await fileSystem.removeTargetFile(relativePath: relativePath)
            }
            await reportStep(TaskStepUpdate(sequence: 4, status: .completed, afterHash: targetBlobDigest))

            // Step 5: Independent reread & SHA-256 verification (.verifying)
            await reportStep(TaskStepUpdate(sequence: 5, status: .running))
            journal.phase = .verifying
            journal.updatedAt = Date()
            try await journalStore.save(journal)

            // Safe-point cancellation check after mutation: caught below to trigger rollback.
            try Task.checkCancellation()

            let rereadData = try await fileSystem.readFileData(relativePath: relativePath)
            try Task.checkCancellation()

            if targetExisted {
                guard let rereadData else {
                    throw OsmiumError.verificationExistenceMismatch(expectedExisted: true, actualExisted: false)
                }
                let actualHash = TextDiffEngine.sha256Hex(rereadData)
                guard actualHash == targetBlobDigest, Int64(rereadData.count) == targetBytes else {
                    throw OsmiumError.verificationMismatch(expectedHash: targetBlobDigest, actualHash: actualHash)
                }
            } else {
                if rereadData != nil {
                    throw OsmiumError.verificationExistenceMismatch(expectedExisted: false, actualExisted: true)
                }
            }
            await reportStep(
                TaskStepUpdate(
                    sequence: 5,
                    status: .completed,
                    beforeHash: journal.beforeHash,
                    afterHash: journal.afterHash
                )
            )

            // Step 6: Commit version & finalize journal (.completed)
            await reportStep(TaskStepUpdate(sequence: 6, status: .running))
            let commitManifest = VersionManifest(
                versionID: UUID(),
                assetID: asset.id,
                parentVersionID: backupVersion.id,
                direction: commitDirection,
                taskID: taskID,
                note: note,
                entries: [
                    VersionEntry(
                        relativePath: relativePath,
                        existed: targetExisted,
                        blobDigest: targetBlobDigest,
                        bytes: targetBytes
                    )
                ]
            )
            let committedVersion = try await versionStore.save(
                manifest: commitManifest,
                relativePath: relativePath,
                pinned: false
            )

            if let stagedRelativePath {
                await fileSystem.removeStagedFile(stagedRelativePath: stagedRelativePath)
            }
            journal.stagedRelativePath = nil
            journal.phase = .completed
            journal.updatedAt = Date()
            try await journalStore.save(journal)
            await reportStep(TaskStepUpdate(sequence: 6, status: .completed, afterHash: journal.afterHash))

            return WriteReceipt(
                taskID: taskID,
                transactionID: journal.id,
                backupVersionID: backupVersion.id,
                committedVersionID: committedVersion.id,
                verifiedExisted: targetExisted,
                verifiedHash: targetBlobDigest,
                verifiedBytes: targetBytes
            )
        } catch {
            if let staged = journal.stagedRelativePath {
                await fileSystem.removeStagedFile(stagedRelativePath: staged)
                journal.stagedRelativePath = nil
            }

            if !enteredMutationPhase {
                journal.phase = .failed
                journal.errorMessage = error.localizedDescription
                journal.updatedAt = Date()
                try? await journalStore.save(journal)
                await reportStep(TaskStepUpdate(sequence: 3, status: .failed, detail: error.localizedDescription))
                throw error
            }

            // Mutation phase was entered: perform verified rollback in an uncancelled context.
            journal.phase = .rollingBack
            journal.errorMessage = error.localizedDescription
            journal.updatedAt = Date()
            try? await journalStore.save(journal)

            do {
                let rollbackJournal = journal
                try await Task<Void, Error> { [self] in
                    try await self.performVerifiedRollback(journal: rollbackJournal)
                }.value
                journal.phase = .failed
                journal.updatedAt = Date()
                try? await journalStore.save(journal)
                await reportStep(
                    TaskStepUpdate(
                        sequence: 5,
                        status: .failed,
                        detail: "Rolled back: \(error.localizedDescription)"
                    )
                )
            } catch let rollbackError {
                journal.needsManualResolution = true
                journal.errorMessage = "Rollback failed: \(rollbackError.localizedDescription)"
                journal.updatedAt = Date()
                try? await journalStore.save(journal)
                await reportStep(
                    TaskStepUpdate(
                        sequence: 5,
                        status: .failed,
                        detail: journal.errorMessage
                    )
                )
                throw OsmiumError.rollbackFailed(
                    originalError: error.localizedDescription,
                    rollbackError: rollbackError.localizedDescription
                )
            }

            throw error
        }
    }

    private func performVerifiedRollback(journal: WriteTransactionJournal) async throws {
        if journal.beforeExisted {
            guard let digest = journal.backupBlobDigest else {
                throw OsmiumError.blobMissing(journal.backupVersionID.uuidString)
            }
            let backupData = try await blobStore.read(digest: digest)
            let rollbackStage = try await fileSystem.writeStagedFile(data: backupData, transactionID: journal.id)
            defer {
                Task { await fileSystem.removeStagedFile(stagedRelativePath: rollbackStage) }
            }
            try await fileSystem.atomicReplace(
                stagedRelativePath: rollbackStage,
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
}
