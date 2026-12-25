import Foundation
import XCTest
@testable import Osmium

/// draft/apply contract: edits stay page-local, Apply runs once, and a failure keeps
/// the draft so the user can retry or discard.
final class EditorDraftControllerTests: XCTestCase {
    private struct Sentinel: Error {}

    @MainActor
    func testNothingIsCommittedUntilApply() async {
        let controller = EditorDraftController()
        XCTAssertFalse(controller.isDirty)
        XCTAssertFalse(controller.canApply)

        var committed = false
        await controller.commit {
            committed = true
            return nil
        }
        XCTAssertFalse(committed, "A clean draft must not reach the engine")
        XCTAssertNil(controller.failureMessage)

        controller.markDraftChanged()
        XCTAssertTrue(controller.isDirty)
        XCTAssertTrue(controller.canApply)

        await controller.commit {
            committed = true
            return nil
        }
        XCTAssertTrue(committed)
        XCTAssertFalse(controller.isDirty, "A verified commit clears the dirty state")
        XCTAssertEqual(controller.appliedCount, 1)
    }

    @MainActor
    func testFailureKeepsTheDraftAndReportsTheRealReason() async {
        let controller = EditorDraftController()
        controller.markDraftChanged()

        await controller.commit {
            throw EditorError.verificationFailed("Post-write reread SHA-256 mismatch.")
        }

        XCTAssertTrue(controller.isDirty, "A failed commit must not clear the draft")
        XCTAssertTrue(controller.canApply, "Retry must stay available")
        XCTAssertEqual(controller.failureMessage, "Post-write reread SHA-256 mismatch.")
        XCTAssertNil(controller.successMessage)
        XCTAssertEqual(controller.appliedCount, 0)
    }

    @MainActor
    func testReopenFailureAfterSaveMovesBaselineAndReportsSaved() async {
        let controller = EditorDraftController()
        controller.markDraftChanged()

        await controller.commit(
            { nil },
            reopen: { throw EditorError.verificationFailed("Reopen mismatch.") }
        )

        // The save landed: the draft must not stay dirty, or a retry would
        // fail against the moved generation forever.
        XCTAssertFalse(controller.isDirty)
        XCTAssertEqual(controller.appliedCount, 1)
        XCTAssertNil(controller.successMessage)
        XCTAssertTrue(
            controller.failureMessage?.contains("Reopen mismatch.") == true,
            "expected saved-but-reopen-failed message, got \(controller.failureMessage ?? "nil")"
        )
    }

    @MainActor
    func testDuplicateSubmissionIsRefusedWhileApplying() async {
        let controller = EditorDraftController()
        controller.markDraftChanged()

        await controller.commit {
            XCTAssertTrue(controller.isApplying)
            XCTAssertFalse(controller.canApply, "A second submission must be refused")
            await controller.commit {
                XCTFail("Duplicate submission reached the engine")
                return nil
            }
            return nil
        }

        XCTAssertFalse(controller.isDirty)
    }

    @MainActor
    func testEditMadeDuringApplyRemainsDirty() async {
        let controller = EditorDraftController()
        controller.markDraftChanged()

        await controller.commit {
            controller.markDraftChanged()
            return nil
        }

        XCTAssertTrue(controller.isDirty)
        XCTAssertTrue(controller.canApply)
        XCTAssertEqual(controller.appliedCount, 1)
    }

    @MainActor
    func testDiscardReturnsToTheBaseline() async {
        let controller = EditorDraftController()
        controller.markDraftChanged()
        controller.markBaseline()
        XCTAssertFalse(controller.isDirty)

        controller.markDraftChanged()
        controller.failureMessage = "stale"
        controller.markBaseline()
        XCTAssertFalse(controller.isDirty)
    }

    @MainActor
    func testResetClearsEverySignal() {
        let controller = EditorDraftController()
        controller.markDraftChanged()
        controller.noteFailure(Sentinel())
        controller.reset()

        XCTAssertFalse(controller.isDirty)
        XCTAssertFalse(controller.isApplying)
        XCTAssertNil(controller.failureMessage)
        XCTAssertNil(controller.successMessage)
        XCTAssertNil(controller.lastReceipt)
        XCTAssertEqual(controller.appliedCount, 0)
    }

    @MainActor
    func testExternalDirtyDrivesTheControllerWithoutACommit() {
        let controller = EditorDraftController()
        controller.updateExternalDirty(true)
        XCTAssertTrue(controller.isDirty)
        controller.updateExternalDirty(true)
        XCTAssertTrue(controller.isDirty)
        controller.updateExternalDirty(false)
        XCTAssertFalse(controller.isDirty)
    }
}
