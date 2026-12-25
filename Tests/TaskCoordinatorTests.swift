import Foundation
import XCTest
@testable import Osmium

final class TaskCoordinatorTests: XCTestCase {
    private var harness: TestHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try TestHarness(name: "TaskCoordinator")
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    func testDuplicateIdempotencyKeyReturnsExistingCompletedResult() async throws {
        let fileName = "idempotent.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let content = Data("same-payload".utf8)
        let key = "fixed-idempotency-key-1"

        let plan = WritePlan(
            idempotencyKey: key,
            asset: asset,
            relativePath: fileName,
            expectedBaseExisted: false,
            expectedBaseHash: nil,
            newContent: content
        )

        let first = try await harness.writeUseCase.writeFile(plan: plan)
        let second = try await harness.writeUseCase.writeFile(plan: plan)

        XCTAssertEqual(first.taskID, second.taskID)
        XCTAssertEqual(first.transactionID, second.transactionID)
        XCTAssertEqual(first.committedVersionID, second.committedVersionID)

        let replaceCount = await harness.fileSystem.currentReplaceCount()
        XCTAssertEqual(replaceCount, 1)

        let allTasks = try await harness.taskStore.allTasks()
        XCTAssertEqual(allTasks.count, 1)
    }

    func testDuplicateIdempotencyKeyCoalescesConcurrentSubmissions() async throws {
        let fileName = "concurrent-idempotent.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let content = Data("shared-concurrent-write".utf8)
        let key = "concurrent-key-1"

        let stageEntered = AsyncSignal()
        await harness.fileSystem.pauseAtStage {
            Task { await stageEntered.signal() }
        }

        let plan = WritePlan(
            idempotencyKey: key,
            asset: asset,
            relativePath: fileName,
            expectedBaseExisted: false,
            expectedBaseHash: nil,
            newContent: content
        )

        let writeUseCase = harness.writeUseCase
        let firstTask = Task { try await writeUseCase.writeFile(plan: plan) }
        await stageEntered.wait()

        let secondTask = Task { try await writeUseCase.writeFile(plan: plan) }
        // Give secondTask a moment to coalesce onto the in-flight key
        try await Task.sleep(for: .milliseconds(50))
        await harness.fileSystem.resumeStageGate()

        let r1 = try await firstTask.value
        let r2 = try await secondTask.value

        XCTAssertEqual(r1.taskID, r2.taskID)
        XCTAssertEqual(r1.transactionID, r2.transactionID)
        let replaceCount = await harness.fileSystem.currentReplaceCount()
        XCTAssertEqual(replaceCount, 1)
    }

    func testCancellationBeforeReplaceAbortsWithoutMutatingTarget() async throws {
        let fileName = "cancel-before.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let original = Data("untouched-original".utf8)

        let initial = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: false,
                expectedBaseHash: nil,
                newContent: original
            )
        )

        let stageEntered = AsyncSignal()
        await harness.fileSystem.pauseAtStage {
            Task { await stageEntered.signal() }
        }

        let writeUseCase = harness.writeUseCase
        let task = Task {
            try await writeUseCase.writeFile(
                plan: WritePlan(
                    asset: asset,
                    relativePath: fileName,
                    expectedBaseExisted: true,
                    expectedBaseHash: initial.verifiedHash,
                    newContent: Data("should-not-commit".utf8)
                )
            )
        }

        await stageEntered.wait()
        task.cancel()
        try await Task.sleep(for: .milliseconds(30))
        await harness.fileSystem.resumeStageGate()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch let error as OsmiumError {
            XCTAssertEqual(error, .cancelled)
        } catch is CancellationError {
            // Also acceptable cancellation error type
        }

        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, original)

        let tasks = try await harness.taskStore.allTasks()
        XCTAssertEqual(tasks.first?.state, .cancelled)
    }

    func testCancellationDuringVerificationTriggersRollback() async throws {
        let fileName = "cancel-verify.txt"
        let asset = Asset.validationFile(relativePath: fileName)
        let original = Data("keep-me-safe".utf8)

        let initial = try await harness.writeUseCase.writeFile(
            plan: WritePlan(
                asset: asset,
                relativePath: fileName,
                expectedBaseExisted: false,
                expectedBaseHash: nil,
                newContent: original
            )
        )

        let verifyEntered = AsyncSignal()
        await harness.fileSystem.pauseAtVerifyRead {
            Task { await verifyEntered.signal() }
        }

        let writeUseCase = harness.writeUseCase
        let task = Task {
            try await writeUseCase.writeFile(
                plan: WritePlan(
                    asset: asset,
                    relativePath: fileName,
                    expectedBaseExisted: true,
                    expectedBaseHash: initial.verifiedHash,
                    newContent: Data("mutated-then-cancelled".utf8)
                )
            )
        }

        await verifyEntered.wait()
        task.cancel()
        try await Task.sleep(for: .milliseconds(30))
        await harness.fileSystem.resumeVerifyReadGate()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation after safe point")
        } catch let error as OsmiumError {
            XCTAssertEqual(error, .cancelled)
        } catch is CancellationError {
            // Acceptable
        }

        // Verify replacement occurred and was rolled back cleanly to original content
        let replaceCount = await harness.fileSystem.currentReplaceCount()
        XCTAssertEqual(replaceCount, 3)

        let diskData = try await harness.fileSystem.readFileData(relativePath: fileName)
        XCTAssertEqual(diskData, original)

        let journals = try await harness.journalStore.allJournals()
        let cancelledHash = TextDiffEngine.sha256Hex(Data("mutated-then-cancelled".utf8))
        let journal = try XCTUnwrap(journals.first(where: { $0.afterHash == cancelledHash }))
        XCTAssertEqual(journal.phase, .failed)
        XCTAssertEqual(journal.needsManualResolution, false)

        let taskRecord = try await harness.taskStore.task(id: journal.taskID)
        XCTAssertEqual(taskRecord?.state, .cancelled)
    }

    func testSerialExecutionPerAsset() async throws {
        let assetID = "write-validation:serial.txt"
        let recorder = ExecutionOrderRecorder()
        let coordinator = harness.coordinator

        let firstEntered = AsyncSignal()

        let t1 = Task {
            try await coordinator.withAssetLock(for: assetID) {
                await recorder.append("start-1")
                await firstEntered.signal()
                try await Task.sleep(for: .milliseconds(80))
                await recorder.append("end-1")
            }
        }

        await firstEntered.wait()

        let t2 = Task {
            try await coordinator.withAssetLock(for: assetID) {
                await recorder.append("start-2")
                await recorder.append("end-2")
            }
        }

        try await t1.value
        try await t2.value

        let events = await recorder.events()
        XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
    }

    func testCancellingStaleTaskWithoutLiveHandlePersistsCancelledState() async throws {
        // A queued record left behind by a previous launch has no live
        // handle in this coordinator; cancelling must still terminate it.
        let stale = TaskRecord(
            idempotencyKey: "stale-queued",
            kind: .safeWrite,
            assetID: "documents:stale.txt",
            title: "Stale",
            state: .queued,
            planHash: "plan"
        )
        try await harness.taskStore.save(stale)

        await harness.coordinator.cancel(taskID: stale.id)

        let stored = try await harness.taskStore.task(id: stale.id)
        XCTAssertEqual(stored?.state, .cancelled)
        XCTAssertEqual(stored?.isCancellable, false)
        XCTAssertNotNil(stored?.completedAt)
    }

    func testCancellingCompletedTaskDoesNotOverwriteTerminalState() async throws {
        let completed = TaskRecord(
            idempotencyKey: "already-completed",
            kind: .safeWrite,
            assetID: "documents:done.txt",
            title: "Done",
            state: .completed,
            planHash: "plan",
            isCancellable: false
        )
        try await harness.taskStore.save(completed)

        await harness.coordinator.cancel(taskID: completed.id)

        let stored = try await harness.taskStore.task(id: completed.id)
        XCTAssertEqual(stored?.state, .completed)
    }
}

private actor ExecutionOrderRecorder {
    private var log: [String] = []

    func append(_ entry: String) {
        log.append(entry)
    }

    func events() -> [String] {
        log
    }
}
