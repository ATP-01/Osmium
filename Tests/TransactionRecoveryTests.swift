import Foundation
import XCTest
@testable import Osmium

final class TransactionRecoveryTests: XCTestCase {
    private var harness: TestHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try TestHarness(name: "Recovery")
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    func testRecoveryRollsBackUnwrittenPreparedTransaction() async throws {
        let fileName = "unwritten.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let beforeData = Data("before-state".utf8)
        let afterData = Data("after-state".utf8)

        let targetURL = try harness.fileSystem.validateRelativePath(fileName)
        try beforeData.write(to: targetURL, options: .atomic)

        let beforeBlob = try await harness.blobStore.store(data: beforeData)
        let afterBlob = try await harness.blobStore.store(data: afterData)
        let taskID = UUID()
        let txID = UUID()
        let staged = try await harness.fileSystem.writeStagedFile(data: afterData, transactionID: txID)

        let journal = WriteTransactionJournal(
            id: txID,
            taskID: taskID,
            assetID: asset.id,
            relativePath: fileName,
            phase: .prepared,
            beforeExisted: true,
            beforeHash: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterHash: afterBlob.digest,
            afterBytes: afterBlob.bytes,
            backupVersionID: UUID(),
            backupBlobDigest: beforeBlob.digest,
            targetBlobDigest: afterBlob.digest,
            stagedRelativePath: staged
        )
        try await harness.journalStore.save(journal)

        let report = try await harness.recoveryUseCase.scanAndRecover()
        XCTAssertEqual(report.scannedCount, 1)
        XCTAssertEqual(report.autoRolledBackIDs, [txID])
        XCTAssertTrue(report.blockedForManualResolution.isEmpty)

        let recoveredJournal = try await harness.journalStore.journal(id: txID)
        XCTAssertEqual(recoveredJournal?.phase, .failed)
        XCTAssertEqual(recoveredJournal?.recoveryDiagnosis, .untouched)
        XCTAssertNil(recoveredJournal?.stagedRelativePath)

        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, beforeData)
    }

    func testRecoveryMarksPreparedNoOpTransactionAsUntouchedFailed() async throws {
        let fileName = "prepared-noop.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let sameData = Data("unchanged-content".utf8)

        let targetURL = try harness.fileSystem.validateRelativePath(fileName)
        try sameData.write(to: targetURL, options: .atomic)

        let blob = try await harness.blobStore.store(data: sameData)
        let taskID = UUID()
        let txID = UUID()
        let staged = try await harness.fileSystem.writeStagedFile(data: sameData, transactionID: txID)

        let backupVersion = try await harness.versionStore.save(
            manifest: VersionManifest(
                versionID: UUID(),
                assetID: asset.id,
                direction: .preWriteBackup,
                taskID: taskID,
                entries: [VersionEntry(relativePath: fileName, existed: true, blobDigest: blob.digest, bytes: blob.bytes)]
            ),
            relativePath: fileName,
            pinned: true
        )

        let seededTask = TaskRecord(
            id: taskID,
            idempotencyKey: "prepared-noop-key",
            kind: .safeWrite,
            assetID: asset.id,
            title: fileName,
            state: .running,
            planHash: blob.digest,
            transactionID: txID
        )
        try await harness.taskStore.save(seededTask)

        let journal = WriteTransactionJournal(
            id: txID,
            taskID: taskID,
            assetID: asset.id,
            relativePath: fileName,
            phase: .prepared,
            beforeExisted: true,
            beforeHash: blob.digest,
            beforeBytes: blob.bytes,
            afterExisted: true,
            afterHash: blob.digest,
            afterBytes: blob.bytes,
            backupVersionID: backupVersion.id,
            backupBlobDigest: blob.digest,
            targetBlobDigest: blob.digest,
            stagedRelativePath: staged
        )
        try await harness.journalStore.save(journal)

        let report = try await harness.recoveryUseCase.scanAndRecover()
        XCTAssertTrue(report.autoCompletedIDs.isEmpty)
        XCTAssertEqual(report.autoRolledBackIDs, [txID])
        XCTAssertTrue(report.blockedForManualResolution.isEmpty)

        let recoveredJournal = try await harness.journalStore.journal(id: txID)
        XCTAssertEqual(recoveredJournal?.phase, .failed)
        XCTAssertEqual(recoveredJournal?.recoveryDiagnosis, .untouched)
        XCTAssertNil(recoveredJournal?.stagedRelativePath)

        // Must NOT create any new commit version for a .prepared transaction
        let versions = try await harness.versionStore.versions(for: asset.id)
        XCTAssertEqual(versions.count, 1)
        XCTAssertEqual(versions.first?.id, backupVersion.id)

        let updatedTask = try await harness.taskStore.task(id: taskID)
        XCTAssertEqual(updatedTask?.state, .failed)
        XCTAssertNil(updatedTask?.resultVersionID)

        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, sameData)
    }

    func testRecoveryCompletesAlreadyCommittedVerifyingTransaction() async throws {
        let fileName = "committed.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let beforeData = Data("old-value".utf8)
        let afterData = Data("new-value-already-on-disk".utf8)

        let targetURL = try harness.fileSystem.validateRelativePath(fileName)
        try afterData.write(to: targetURL, options: .atomic)

        let beforeBlob = try await harness.blobStore.store(data: beforeData)
        let afterBlob = try await harness.blobStore.store(data: afterData)
        let taskID = UUID()
        let txID = UUID()
        let backupVersion = try await harness.versionStore.save(
            manifest: VersionManifest(
                versionID: UUID(),
                assetID: asset.id,
                direction: .preWriteBackup,
                taskID: taskID,
                entries: [VersionEntry(relativePath: fileName, existed: true, blobDigest: beforeBlob.digest, bytes: beforeBlob.bytes)]
            ),
            relativePath: fileName,
            pinned: true
        )

        let journal = WriteTransactionJournal(
            id: txID,
            taskID: taskID,
            assetID: asset.id,
            relativePath: fileName,
            phase: .verifying,
            beforeExisted: true,
            beforeHash: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterHash: afterBlob.digest,
            afterBytes: afterBlob.bytes,
            backupVersionID: backupVersion.id,
            backupBlobDigest: beforeBlob.digest,
            targetBlobDigest: afterBlob.digest
        )
        try await harness.journalStore.save(journal)

        let report = try await harness.recoveryUseCase.scanAndRecover()
        XCTAssertEqual(report.autoCompletedIDs, [txID])
        XCTAssertTrue(report.blockedForManualResolution.isEmpty)

        let updated = try await harness.journalStore.journal(id: txID)
        XCTAssertEqual(updated?.phase, .completed)
        XCTAssertEqual(updated?.recoveryDiagnosis, .alreadyCommitted)

        let versions = try await harness.versionStore.versions(for: asset.id)
        XCTAssertEqual(versions.count, 2)
        XCTAssertTrue(versions.contains { $0.direction == .recoveryCommit && $0.contentDigest == afterBlob.digest })
    }

    func testRecoveryFinishesInterruptedRollback() async throws {
        let fileName = "rollingback.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let beforeData = Data("safe-original".utf8)
        let afterData = Data("unwanted-after".utf8)

        // Target still holds afterData when crash occurred in .rollingBack
        let targetURL = try harness.fileSystem.validateRelativePath(fileName)
        try afterData.write(to: targetURL, options: .atomic)

        let beforeBlob = try await harness.blobStore.store(data: beforeData)
        let afterBlob = try await harness.blobStore.store(data: afterData)
        let txID = UUID()

        let journal = WriteTransactionJournal(
            id: txID,
            taskID: UUID(),
            assetID: asset.id,
            relativePath: fileName,
            phase: .rollingBack,
            beforeExisted: true,
            beforeHash: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterHash: afterBlob.digest,
            afterBytes: afterBlob.bytes,
            backupVersionID: UUID(),
            backupBlobDigest: beforeBlob.digest,
            targetBlobDigest: afterBlob.digest
        )
        try await harness.journalStore.save(journal)

        let report = try await harness.recoveryUseCase.scanAndRecover()
        XCTAssertEqual(report.autoRolledBackIDs, [txID])

        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, beforeData)
    }

    func testRecoveryDetectsExternalModificationAndBlocksAutoOverwrite() async throws {
        let fileName = "external-mod.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let beforeData = Data("before".utf8)
        let afterData = Data("intended-after".utf8)
        let externalData = Data("unexpected-external-edit".utf8)

        let targetURL = try harness.fileSystem.validateRelativePath(fileName)
        try externalData.write(to: targetURL, options: .atomic)

        let beforeBlob = try await harness.blobStore.store(data: beforeData)
        let afterBlob = try await harness.blobStore.store(data: afterData)
        let txID = UUID()

        let journal = WriteTransactionJournal(
            id: txID,
            taskID: UUID(),
            assetID: asset.id,
            relativePath: fileName,
            phase: .writing,
            beforeExisted: true,
            beforeHash: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterHash: afterBlob.digest,
            afterBytes: afterBlob.bytes,
            backupVersionID: UUID(),
            backupBlobDigest: beforeBlob.digest,
            targetBlobDigest: afterBlob.digest
        )
        try await harness.journalStore.save(journal)

        let report = try await harness.recoveryUseCase.scanAndRecover()
        XCTAssertTrue(report.autoCompletedIDs.isEmpty)
        XCTAssertTrue(report.autoRolledBackIDs.isEmpty)
        XCTAssertEqual(report.blockedForManualResolution.count, 1)
        XCTAssertEqual(report.blockedForManualResolution.first?.id, txID)
        XCTAssertEqual(report.blockedForManualResolution.first?.recoveryDiagnosis, .externalModification)

        // Disk content MUST NOT be overwritten automatically
        let diskAfterScan = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskAfterScan, externalData)

        // Normal writes to the asset MUST be blocked until manually resolved
        do {
            _ = try await harness.writeUseCase.writeFile(
                plan: WritePlan(
                    asset: asset,
                    relativePath: fileName,
                    expectedBaseExisted: true,
                    expectedBaseHash: TextDiffEngine.sha256Hex(externalData),
                    newContent: Data("blocked-write".utf8)
                )
            )
            XCTFail("Expected assetBlockedForRecovery error")
        } catch let error as OsmiumError {
            guard case .assetBlockedForRecovery(let blockedAssetID, let blockedTxID) = error else {
                XCTFail("Expected assetBlockedForRecovery, got \(error)")
                return
            }
            XCTAssertEqual(blockedAssetID, asset.id)
            XCTAssertEqual(blockedTxID, txID)
        }

        // Manual resolution: forceRestoreBackup backs up external content and restores beforeData
        let resolved = try await harness.recoveryUseCase.resolveManually(
            transactionID: txID,
            choice: .forceRestoreBackup
        )
        XCTAssertFalse(resolved.needsManualResolution)
        XCTAssertEqual(resolved.phase, .failed)

        let diskAfterResolve = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskAfterResolve, beforeData)

        // Verify external state was preserved in version history before overwrite
        let versions = try await harness.versionStore.versions(for: asset.id)
        let externalHash = TextDiffEngine.sha256Hex(externalData)
        XCTAssertTrue(versions.contains { $0.direction == .preRestoreBackup && $0.contentDigest == externalHash })
    }
}
