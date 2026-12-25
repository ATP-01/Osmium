import Foundation
import XCTest
@testable import Osmium

/// Covers batch error hashing and the default window path probe.
final class FileOperationModelTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumTests-FileOperationModels-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    // MARK: - FileOperationError: Hashable

    func testFileOperationErrorIsHashableWithFullPayload() {
        let errors: [FileOperationError] = [
            .invalidPath("/a"),
            .invalidPath("/b"),
            .pathTraversalDetected("/a/../b"),
            .xattrFailed(path: "/a", name: "com.apple.quarantine", errno: 1),
            .xattrFailed(path: "/a", name: "com.apple.quarantine", errno: 2),
            .ioFailed(path: nil, errno: 5, message: "I/O error"),
            .ioFailed(path: "/a", errno: 5, message: "I/O error"),
            .rollbackFailed(original: "x", rollback: "y"),
            .windowLimitReached(12),
            .cancelled
        ]

        // Distinct payloads must not collapse into one bucket.
        XCTAssertEqual(Set(errors).count, errors.count)

        // Identical payloads must hash and compare equal.
        let lhs = FileOperationError.xattrFailed(path: "/a", name: "n", errno: 7)
        let rhs = FileOperationError.xattrFailed(path: "/a", name: "n", errno: 7)
        XCTAssertEqual(lhs, rhs)
        XCTAssertEqual(lhs.hashValue, rhs.hashValue)
        XCTAssertEqual(Set([lhs, rhs]).count, 1)
    }

    func testFileBatchItemOutcomeHashingPreservesErrorInformation() {
        let failed = FileBatchItemOutcome(
            sourcePath: "/src/a",
            destinationPath: nil,
            status: .failed,
            error: .alreadyExists("/dst/a")
        )
        let succeeded = FileBatchItemOutcome(
            sourcePath: "/src/a",
            destinationPath: "/dst/a",
            status: .succeeded
        )
        let failedElsewhere = FileBatchItemOutcome(
            sourcePath: "/src/a",
            destinationPath: nil,
            status: .failed,
            error: .alreadyExists("/dst/b")
        )

        XCTAssertEqual(failed.error, FileOperationError.alreadyExists("/dst/a"))
        XCTAssertNil(succeeded.error)
        XCTAssertNotEqual(failed, succeeded)
        XCTAssertNotEqual(failed, failedElsewhere)
        XCTAssertEqual(Set([failed, succeeded, failedElsewhere]).count, 3)

        // Optional error participates in hashing in both directions.
        var byOutcome: [FileBatchItemOutcome: String] = [:]
        byOutcome[failed] = "failed"
        byOutcome[succeeded] = "succeeded"
        byOutcome[failedElsewhere] = "failedElsewhere"
        XCTAssertEqual(byOutcome.count, 3)
        XCTAssertEqual(byOutcome[failed], "failed")
        XCTAssertEqual(byOutcome[failedElsewhere], "failedElsewhere")
    }

    func testFileBatchMutationReportIsHashableWithFirstError() {
        let outcome = FileBatchItemOutcome(
            sourcePath: "/src/a",
            destinationPath: nil,
            status: .failed,
            error: .permissionDenied("/src/a")
        )
        let report = FileBatchMutationReport(
            outcomes: [outcome],
            succeededCount: 0,
            failedCount: 1,
            skippedCount: 0,
            replacedCount: 0,
            keptSourceDirectories: [],
            firstError: .permissionDenied("/src/a")
        )
        let sameReport = FileBatchMutationReport(
            outcomes: [outcome],
            succeededCount: 0,
            failedCount: 1,
            skippedCount: 0,
            replacedCount: 0,
            keptSourceDirectories: [],
            firstError: .permissionDenied("/src/a")
        )
        let otherReport = FileBatchMutationReport(
            outcomes: [outcome],
            succeededCount: 0,
            failedCount: 1,
            skippedCount: 0,
            replacedCount: 0,
            keptSourceDirectories: [],
            firstError: .permissionDenied("/src/b")
        )

        XCTAssertEqual(report, sameReport)
        XCTAssertEqual(report.hashValue, sameReport.hashValue)
        XCTAssertNotEqual(report, otherReport)
        XCTAssertEqual(Set([report, sameReport, otherReport]).count, 2)
        XCTAssertEqual(report.firstError, FileOperationError.permissionDenied("/src/a"))
    }

    // MARK: - WindowSessionManager.defaultPathExists

    func testDefaultPathExistsAcceptsOnlyRealDirectories() throws {
        let dir = tempRoot.appendingPathComponent("real-dir", isDirectory: true)
        let file = tempRoot.appendingPathComponent("plain-file.txt", isDirectory: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("content".utf8).write(to: file, options: .atomic)

        XCTAssertTrue(WindowSessionManager.defaultPathExists(dir.path))
        XCTAssertFalse(WindowSessionManager.defaultPathExists(file.path))
        XCTAssertFalse(WindowSessionManager.defaultPathExists(tempRoot.appendingPathComponent("missing").path))
    }

    func testDefaultPathExistsDoesNotFollowSymlinks() throws {
        let dir = tempRoot.appendingPathComponent("target-dir", isDirectory: true)
        let link = tempRoot.appendingPathComponent("link-to-dir", isDirectory: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)

        // lstat-based probe: a symlink to a directory is still not a directory.
        XCTAssertTrue(WindowSessionManager.defaultPathExists(dir.path))
        XCTAssertFalse(WindowSessionManager.defaultPathExists(link.path))
    }

    func testDefaultPathExistsIsUsableAsPublicDefaultArgument() async throws {
        let paths = StoragePaths(rootDirectory: tempRoot)
        try paths.ensureDirectoriesExist()

        // Exercises the public default argument from a caller site.
        let manager = WindowSessionManager(storagePaths: paths)
        let windows = await manager.allWindows()
        XCTAssertEqual(windows.count, 1)

        let dir = tempRoot.appendingPathComponent("live-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entry = WindowTabEntry.folder(path: dir.path, title: "Live", readOnly: false, titleKey: nil)
        try await manager.updateStack([entry], forTab: 0, inWindowID: windows[0].id)

        let state = await manager.savedState()
        XCTAssertEqual(state.windows[0].tabStacks[0], [entry])
    }

    func testDefaultProbePrunesFoldersRemovedFromDiskOnRebuild() async throws {
        let paths = StoragePaths(rootDirectory: tempRoot)
        try paths.ensureDirectoriesExist()

        let dir = tempRoot.appendingPathComponent("doomed-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let manager = WindowSessionManager(storagePaths: paths)
        let firstID = await manager.currentWindow().id
        let entry = WindowTabEntry.folder(path: dir.path, title: "Doomed", readOnly: false, titleKey: nil)
        try await manager.updateStack([entry], forTab: 0, inWindowID: firstID)

        // A second window makes the first one non-front, so a memory warning evicts its live state.
        _ = try await manager.addWindow()
        try FileManager.default.removeItem(at: dir)

        let warning = await manager.handleMemoryWarning()
        XCTAssertTrue(warning.evictedWindowIDs.contains(firstID))

        // Rebuilding the evicted window prunes missing folders through the default probe.
        _ = try await manager.selectWindow(id: firstID)

        let state = await manager.savedState()
        let restored = state.windows.first { $0.id == firstID }
        XCTAssertEqual(restored?.tabStacks.first?.count, 0)
    }
}
