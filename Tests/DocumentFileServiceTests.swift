import Foundation
import XCTest
@testable import Osmium

final class DocumentFileServiceTests: XCTestCase {
    private var tempRoot: URL!
    private var documentsRoot: URL!
    private var storagePaths: StoragePaths!
    private var blobStore: JSONBlobStore!
    private var versionStore: JSONVersionStore!
    private var service: DocumentFileService!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumDocumentFileTests-\(UUID().uuidString)", isDirectory: true)
        let docs = base.appendingPathComponent("Documents", isDirectory: true)
        let support = base.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let paths = StoragePaths(rootDirectory: support)
        try paths.ensureDirectoriesExist()

        self.tempRoot = base
        self.documentsRoot = docs
        self.storagePaths = paths
        self.blobStore = JSONBlobStore(paths: paths)
        self.versionStore = JSONVersionStore(paths: paths)
        self.service = DocumentFileService(
            rootURL: docs,
            blobStore: blobStore,
            versionStore: versionStore,
            storagePaths: paths
        )
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        documentsRoot = nil
        storagePaths = nil
        blobStore = nil
        versionStore = nil
        service = nil
        try super.tearDownWithError()
    }

    func testCreateDirectoryAndListSorting() async throws {
        _ = try await service.createDirectory(name: "BetaFolder", inDirectory: "")
        _ = try await service.createDirectory(name: "AlphaFolder", inDirectory: "")
        _ = try await service.createTextFile(name: "zebra.txt", content: "small", inDirectory: "")
        _ = try await service.createTextFile(name: "apple.md", content: String(repeating: "A", count: 500), inDirectory: "")

        let byNameFoldersFirst = try await service.listDirectory(
            relativePath: "",
            sort: .name,
            ascending: true,
            foldersFirst: true
        )
        XCTAssertEqual(byNameFoldersFirst.map(\.name), ["AlphaFolder", "BetaFolder", "apple.md", "zebra.txt"])

        let byNameMixed = try await service.listDirectory(
            relativePath: "",
            sort: .name,
            ascending: true,
            foldersFirst: false
        )
        XCTAssertEqual(byNameMixed.map(\.name), ["AlphaFolder", "apple.md", "BetaFolder", "zebra.txt"])

        let bySizeDesc = try await service.listDirectory(
            relativePath: "",
            sort: .size,
            ascending: false,
            foldersFirst: true
        )
        XCTAssertEqual(bySizeDesc.map(\.name), ["BetaFolder", "AlphaFolder", "apple.md", "zebra.txt"])
    }

    func testCreateReadSaveAndRestoreTextFileInNestedDirectory() async throws {
        _ = try await service.createDirectory(name: "Notes", inDirectory: "")

        let created = try await service.createTextFile(
            name: "todo.txt",
            content: "first line\n",
            inDirectory: "Notes"
        )
        XCTAssertEqual(created.item.relativePath, "Notes/todo.txt")
        XCTAssertEqual(created.sha256, TextDiffEngine.sha256Hex("first line\n"))
        XCTAssertNotNil(created.backupVersionID)
        XCTAssertNotNil(created.committedVersionID)

        let loaded = try await service.readTextFile(relativePath: "Notes/todo.txt")
        XCTAssertEqual(loaded.text, "first line\n")
        XCTAssertEqual(loaded.snapshot.sha256, created.sha256)
        XCTAssertEqual(loaded.versions.count, 2)

        let updated = try await service.saveTextFile(
            relativePath: "Notes/todo.txt",
            content: "first line\nsecond line\n",
            expectedBaseHash: loaded.snapshot.sha256
        )
        XCTAssertEqual(updated.sha256, TextDiffEngine.sha256Hex("first line\nsecond line\n"))

        let rereadAfterSave = try await service.readTextFile(relativePath: "Notes/todo.txt")
        XCTAssertEqual(rereadAfterSave.text, "first line\nsecond line\n")

        let firstCommittedID = try XCTUnwrap(created.committedVersionID)
        let restoreReceipt = try await service.restoreVersion(
            versionID: firstCommittedID,
            relativePath: "Notes/todo.txt",
            expectedBaseExisted: true,
            expectedBaseHash: updated.sha256
        )
        XCTAssertTrue(restoreReceipt.verifiedExisted)
        XCTAssertEqual(restoreReceipt.verifiedHash, created.sha256)

        let rereadAfterRestore = try await service.readTextFile(relativePath: "Notes/todo.txt")
        XCTAssertEqual(rereadAfterRestore.text, "first line\n")
    }

    func testSaveDetectsBaselineConflict() async throws {
        let created = try await service.createTextFile(name: "conflict.txt", content: "v1", inDirectory: "")
        let fileURL = try service.resolveURL(forRelativePath: "conflict.txt")
        try Data("external-edit".utf8).write(to: fileURL, options: .atomic)

        do {
            _ = try await service.saveTextFile(
                relativePath: "conflict.txt",
                content: "v2-stale",
                expectedBaseHash: created.sha256
            )
            XCTFail("Expected baselineConflict")
        } catch let error as OsmiumError {
            guard case .baselineConflict = error else {
                XCTFail("Expected baselineConflict, got \(error)")
                return
            }
        }
    }

    func testRenameItemAndRejectDuplicate() async throws {
        _ = try await service.createTextFile(name: "draft.txt", content: "hello", inDirectory: "")
        _ = try await service.createTextFile(name: "taken.txt", content: "existing", inDirectory: "")

        let renamed = try await service.renameItem(at: "draft.txt", to: "final.txt")
        XCTAssertEqual(renamed.relativePath, "final.txt")

        let items = try await service.listDirectory(relativePath: "", sort: .name, ascending: true, foldersFirst: true)
        XCTAssertEqual(items.map(\.name), ["final.txt", "taken.txt"])

        do {
            _ = try await service.renameItem(at: "final.txt", to: "taken.txt")
            XCTFail("Expected fileAlreadyExists")
        } catch let error as OsmiumError {
            XCTAssertEqual(error, .fileAlreadyExists("taken.txt"))
        }
    }

    func testCopyAndMoveWithGuards() async throws {
        _ = try await service.createDirectory(name: "FolderA", inDirectory: "")
        _ = try await service.createDirectory(name: "FolderB", inDirectory: "")
        _ = try await service.createTextFile(name: "note.txt", content: "copy-me", inDirectory: "FolderA")

        // Copy into same directory should auto-number
        let sameDirCopy = try await service.copyItems(["FolderA/note.txt"], toDirectory: "FolderA")
        XCTAssertEqual(sameDirCopy.first?.name, "note (2).txt")

        // Copy into FolderB
        let copiedToB = try await service.copyItems(["FolderA/note.txt"], toDirectory: "FolderB")
        XCTAssertEqual(copiedToB.first?.relativePath, "FolderB/note.txt")

        // Move colliding name into FolderB must fail cleanly
        do {
            _ = try await service.moveItems(["FolderA/note.txt"], toDirectory: "FolderB")
            XCTFail("Expected fileAlreadyExists")
        } catch let error as OsmiumError {
            XCTAssertEqual(error, .fileAlreadyExists("note.txt"))
        }

        // Move non-colliding file succeeds
        let moved = try await service.moveItems(["FolderA/note (2).txt"], toDirectory: "FolderB")
        XCTAssertEqual(moved.first?.relativePath, "FolderB/note (2).txt")

        // Copying or moving a folder into itself must fail
        do {
            _ = try await service.copyItems(["FolderA"], toDirectory: "FolderA")
            XCTFail("Expected cannotMoveIntoSelf")
        } catch let error as OsmiumError {
            XCTAssertEqual(error, .cannotMoveIntoSelf("FolderA"))
        }

        _ = try await service.createDirectory(name: "Nested", inDirectory: "FolderA")
        do {
            _ = try await service.moveItems(["FolderA"], toDirectory: "FolderA/Nested")
            XCTFail("Expected cannotMoveIntoSelf")
        } catch let error as OsmiumError {
            XCTAssertEqual(error, .cannotMoveIntoSelf("FolderA"))
        }
    }

    func testDeleteItemsAndRejectMissing() async throws {
        _ = try await service.createTextFile(name: "a.txt", content: "1", inDirectory: "")
        _ = try await service.createTextFile(name: "b.txt", content: "2", inDirectory: "")
        _ = try await service.createDirectory(name: "dir", inDirectory: "")

        try await service.deleteItems(["a.txt", "dir"])

        let remaining = try await service.listDirectory(relativePath: "", sort: .name, ascending: true, foldersFirst: true)
        XCTAssertEqual(remaining.map(\.name), ["b.txt"])

        do {
            try await service.deleteItems(["does-not-exist.txt"])
            XCTFail("Expected fileNotFound")
        } catch let error as OsmiumError {
            XCTAssertEqual(error, .fileNotFound("does-not-exist.txt"))
        }
    }

    func testSearchCurrentAndRecursive() async throws {
        _ = try await service.createDirectory(name: "Logs", inDirectory: "")
        _ = try await service.createTextFile(name: "root-report.txt", content: "root", inDirectory: "")
        _ = try await service.createTextFile(name: "nested-report.txt", content: "nested", inDirectory: "Logs")
        _ = try await service.createTextFile(name: "other.txt", content: "other", inDirectory: "Logs")

        let currentMatches = try await service.search(
            query: "report",
            inDirectory: "",
            scope: .currentFolder,
            sort: .name,
            ascending: true,
            foldersFirst: true
        )
        XCTAssertEqual(currentMatches.map(\.relativePath), ["root-report.txt"])

        let recursiveMatches = try await service.search(
            query: "report",
            inDirectory: "",
            scope: .recursive,
            sort: .name,
            ascending: true,
            foldersFirst: true
        )
        XCTAssertEqual(recursiveMatches.map(\.relativePath), ["Logs/nested-report.txt", "root-report.txt"])
    }

    func testRejectsPathTraversalAndInvalidNames() async throws {
        let invalidNames = ["", "   ", ".", "..", ".hidden", "a/b", "a\\b"]
        for name in invalidNames {
            XCTAssertThrowsError(try service.validateItemName(name), "Should reject name: \(name)")
        }

        let traversalPaths = ["../outside.txt", "Notes/../../escape.txt", "Notes/../.."]
        for path in traversalPaths {
            XCTAssertThrowsError(try service.resolveURL(forRelativePath: path), "Should reject path: \(path)")
        }
    }

    func testStorageUsageAndWorkspaceBreakdown() async throws {
        _ = try await service.createDirectory(name: "Archive", inDirectory: "")
        let payload = String(repeating: "X", count: 2048)
        _ = try await service.createTextFile(name: "big.txt", content: payload, inDirectory: "Archive")
        _ = try await service.createTextFile(name: "small.txt", content: "hi", inDirectory: "")

        let usage = try await service.storageUsage()
        XCTAssertEqual(usage.documentsFileCount, 2)
        XCTAssertEqual(usage.documentsFolderCount, 1)
        XCTAssertEqual(usage.documentsBytes, Int64(2048 + 2))
        XCTAssertEqual(usage.recentFiles.count, 2)

        let breakdown = try await service.workspaceBreakdown()
        XCTAssertEqual(breakdown.documentsBytes, Int64(2048 + 2))
        XCTAssertEqual(breakdown.largestFiles.first?.name, "big.txt")
        XCTAssertGreaterThan(breakdown.backupsBytes, 0)
    }
}
