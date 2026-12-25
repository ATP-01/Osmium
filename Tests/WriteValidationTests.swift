import Foundation
import XCTest
@testable import Osmium

final class WriteValidationTests: XCTestCase {
    private var harness: TestHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try TestHarness(name: "WriteValidation")
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    func testCreateNewFileVerifiedWrite() async throws {
        let fileName = "hello.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let content = Data("line 1\nline 2\n".utf8)
        let expectedHash = TextDiffEngine.sha256Hex(content)

        let plan = WritePlan(
            asset: asset,
            relativePath: fileName,
            expectedBaseExisted: false,
            expectedBaseHash: nil,
            newContent: content
        )
        let receipt = try await harness.writeUseCase.writeFile(plan: plan)

        XCTAssertTrue(receipt.verifiedExisted)
        XCTAssertEqual(receipt.verifiedHash, expectedHash)
        XCTAssertEqual(receipt.verifiedBytes, Int64(content.count))

        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, content)

        let versions = try await harness.versionStore.versions(for: asset.id)
        XCTAssertEqual(versions.count, 2)

        let backupVersion = try await harness.versionStore.version(id: receipt.backupVersionID)
        XCTAssertEqual(backupVersion?.existed, false)
        XCTAssertEqual(backupVersion?.pinned, true)

        let committedVersion = try await harness.versionStore.version(id: receipt.committedVersionID)
        XCTAssertEqual(committedVersion?.existed, true)
        XCTAssertEqual(committedVersion?.contentDigest, expectedHash)

        let journal = try await harness.journalStore.journal(id: receipt.transactionID)
        XCTAssertEqual(journal?.phase, .completed)
    }

    func testOverwriteExistingFileCreatesBackupAndVerifiedCommit() async throws {
        let fileName = "config.txt"
        let asset = Asset.validationFile(relativePath: fileName)

        let v1Data = Data("version=1\n".utf8)
        let v1Receipt = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: false,
                expectedBaseHash: nil,
                newContent: v1Data
            )
        )

        let v2Data = Data("version=2\nupdated=true\n".utf8)
        let v2Hash = TextDiffEngine.sha256Hex(v2Data)
        let v2Receipt = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: true,
                expectedBaseHash: v1Receipt.verifiedHash,
                newContent: v2Data
            )
        )

        XCTAssertEqual(v2Receipt.verifiedHash, v2Hash)
        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, v2Data)

        let backupContent = try await harness.writeUseCase.versionContent(versionID: v2Receipt.backupVersionID)
        XCTAssertEqual(backupContent, v1Data)
    }

    func testRestorePreviousVersionAndAbsentBaseline() async throws {
        let fileName = "restore-me.txt"
        let asset = Asset.validationFile(relativePath: fileName)

        let v1Data = Data("first content".utf8)
        let r1 = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: false,
                expectedBaseHash: nil,
                newContent: v1Data
            )
        )

        let v2Data = Data("second content".utf8)
        let r2 = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: true,
                expectedBaseHash: r1.verifiedHash,
                newContent: v2Data
            )
        )

        // Restore back to v1 content
        let restoreToV1 = try await harness.writeUseCase.restoreVersion(
            plan: RestorePlan(
                asset: asset,
                relativePath: fileName,
                targetVersionID: r1.committedVersionID,
                expectedBaseExisted: true,
                expectedBaseHash: r2.verifiedHash
            )
        )
        XCTAssertEqual(restoreToV1.verifiedHash, TextDiffEngine.sha256Hex(v1Data))
        let afterV1Restore = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(afterV1Restore, v1Data)

        // Verify v2 was backed up before restoring v1
        let preRestoreBackup = try await harness.writeUseCase.versionContent(versionID: restoreToV1.backupVersionID)
        XCTAssertEqual(preRestoreBackup, v2Data)

        // Restore back to initial absent baseline (removes file cleanly)
        let restoreToAbsent = try await harness.writeUseCase.restoreVersion(
            plan: RestorePlan(
                asset: asset,
                relativePath: fileName,
                targetVersionID: r1.backupVersionID,
                expectedBaseExisted: true,
                expectedBaseHash: restoreToV1.verifiedHash
            )
        )
        XCTAssertFalse(restoreToAbsent.verifiedExisted)
        XCTAssertNil(restoreToAbsent.verifiedHash)
        let afterAbsentRestore = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertNil(afterAbsentRestore)
    }

    func testVerificationMismatchTriggersAutomaticRollback() async throws {
        let fileName = "integrity.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let originalData = Data("original-safe-data".utf8)

        let initialReceipt = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: false,
                expectedBaseHash: nil,
                newContent: originalData
            )
        )

        await harness.fileSystem.enableTamperNextRereadAfterReplace()

        let intendedNewData = Data("new-unverified-data".utf8)
        let expectedNewHash = TextDiffEngine.sha256Hex(intendedNewData)

        do {
            _ = try await harness.writeUseCase.writeFile(
                plan: WritePlan(
                    asset: asset,
                    relativePath: fileName,
                    expectedBaseExisted: true,
                    expectedBaseHash: initialReceipt.verifiedHash,
                    newContent: intendedNewData
                )
            )
            XCTFail("Expected verificationMismatch error")
        } catch let error as OsmiumError {
            guard case .verificationMismatch(let expectedHash, let actualHash) = error else {
                XCTFail("Expected verificationMismatch, got \(error)")
                return
            }
            XCTAssertEqual(expectedHash, expectedNewHash)
            XCTAssertNotEqual(actualHash, expectedNewHash)
            XCTAssertTrue(error.localizedDescription.contains(String(expectedNewHash.prefix(12))))
        }

        // Initial write + tampered write + verified rollback replace = 3 atomic replacements
        let replaceCount = await harness.fileSystem.currentReplaceCount()
        XCTAssertEqual(replaceCount, 3)

        // Original content must be restored on disk after failed verification
        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, originalData)

        let journals = try await harness.journalStore.allJournals()
        let journal = try XCTUnwrap(journals.first(where: { $0.afterHash == expectedNewHash }))
        XCTAssertEqual(journal.phase, .failed)
        XCTAssertEqual(journal.needsManualResolution, false)

        let task = try await harness.taskStore.task(id: journal.taskID)
        XCTAssertEqual(task?.state, .failed)
    }

    func testExternalChangeBeforeRestoreBlockedByBaselineConflict() async throws {
        let fileName = "restore-conflict.txt"
        let asset = Asset.validationFile(relativePath: fileName)

        let v1Data = Data("version-one".utf8)
        let r1 = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: false,
                expectedBaseHash: nil,
                newContent: v1Data
            )
        )

        let v2Data = Data("version-two".utf8)
        let r2 = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: true,
                expectedBaseHash: r1.verifiedHash,
                newContent: v2Data
            )
        )

        let observedBeforeConflict = try await harness.writeUseCase.currentSnapshot(relativePath: fileName)
        XCTAssertEqual(observedBeforeConflict.sha256, r2.verifiedHash)

        // Simulate external modification after snapshot was captured for restore confirmation
        let targetURL = try harness.fileSystem.validateRelativePath(fileName)
        let externalData = Data("modified-externally-before-restore".utf8)
        let externalHash = TextDiffEngine.sha256Hex(externalData)
        try externalData.write(to: targetURL, options: .atomic)

        do {
            _ = try await harness.writeUseCase.restoreVersion(
                plan: RestorePlan(
                    asset: asset,
                    relativePath: fileName,
                    targetVersionID: r1.committedVersionID,
                    expectedBaseExisted: observedBeforeConflict.existed,
                    expectedBaseHash: observedBeforeConflict.sha256
                )
            )
            XCTFail("Expected baselineConflict error on restore")
        } catch let error as OsmiumError {
            guard case .baselineConflict(let expectedHash, let actualHash) = error else {
                XCTFail("Expected baselineConflict, got \(error)")
                return
            }
            XCTAssertEqual(expectedHash, r2.verifiedHash)
            XCTAssertEqual(actualHash, externalHash)
        }

        // External content must remain untouched on disk
        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, externalData)

        let tasks = try await harness.taskStore.allTasks()
        XCTAssertEqual(tasks.first?.state, .failed)
    }

    func testExternalChangeBeforeWriteBlockedByBaselineConflict() async throws {
        let fileName = "conflict.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let v1Data = Data("baseline".utf8)

        let r1 = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: false,
                expectedBaseHash: nil,
                newContent: v1Data
            )
        )

        // Simulate external modification directly on disk
        let targetURL = try harness.fileSystem.validateRelativePath(fileName)
        let externalData = Data("modified-externally".utf8)
        try externalData.write(to: targetURL, options: .atomic)

        do {
            _ = try await harness.writeUseCase.writeFile(
                plan: WritePlan(
                    asset: asset,
                    relativePath: fileName,
                    expectedBaseExisted: true,
                    expectedBaseHash: r1.verifiedHash,
                    newContent: Data("stale-draft".utf8)
                )
            )
            XCTFail("Expected baselineConflict error")
        } catch let error as OsmiumError {
            guard case .baselineConflict = error else {
                XCTFail("Expected baselineConflict, got \(error)")
                return
            }
        }

        // External file content must remain untouched
        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, externalData)
    }

    func testRejectsTraversalAndInvalidFileNames() throws {
        let invalidNames = ["", "   ", "../escape.txt", "sub/file.txt", "a\\b.txt", ".hidden", ".staging"]
        for name in invalidNames {
            XCTAssertThrowsError(try harness.writeUseCase.validateFileName(name), "Should reject \(name)")
        }
        XCTAssertEqual(try harness.writeUseCase.validateFileName("valid_01.txt"), "valid_01.txt")
    }
}
