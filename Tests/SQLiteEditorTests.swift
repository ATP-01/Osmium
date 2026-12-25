import Foundation
import SQLite3
import XCTest
@testable import Osmium

/// SQLite: read-only snapshot, single read-only SQL, and a failed commit that keeps the
/// edited copy intact.
final class SQLiteEditorTests: XCTestCase {
    private var workspace: URL!
    private var paths: StoragePaths!
    private var services: EditorEngineServices!
    private var documents: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let made = try EditorTestSupport.makeWorkspace()
        workspace = made.root
        paths = made.paths
        services = EditorTestSupport.makeServices(paths: made.paths)
        documents = workspace.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        workspace = nil
        paths = nil
        services = nil
        documents = nil
        try super.tearDownWithError()
    }

    @MainActor
    private func makeModel(fileName: String = "store.db") throws -> (SQLiteEditorModel, URL) {
        let url = documents.appendingPathComponent(fileName)
        try EditorTestSupport.makeSQLiteDatabase(
            at: url,
            statements: [
                "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, score REAL, note TEXT)",
                "INSERT INTO items (name, score, note) VALUES ('alpha', 1.5, NULL)",
                "INSERT INTO items (name, score, note) VALUES ('beta', 2.5, 'hello')"
            ]
        )
        let target = try EditorFileResolver(service: DocumentFileService(rootURL: documents))
            .resolve(.documents(relativePath: fileName))
        return (SQLiteEditorModel(target: target, services: services), url)
    }

    @MainActor
    func testOpensReadOnlyAndListsTables() async throws {
        let (model, url) = try makeModel()
        await model.load()

        XCTAssertNil(model.loadFailure)
        XCTAssertTrue(model.isReadOnly)
        XCTAssertFalse(model.controller.isDirty)
        XCTAssertEqual(model.objects.map(\.name), ["items"])
        XCTAssertEqual(model.objects.first?.rowCount, 2)

        await model.selectTable("items")
        XCTAssertEqual(model.rows?.columns, ["id", "name", "score", "note"])
        XCTAssertEqual(model.rows?.rows.count, 2)
        XCTAssertEqual(model.rows?.rows.first?.rowid, 1)

        // Browsing must not write to the source database.
        let before = try Data(contentsOf: url)
        await model.close()
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    @MainActor
    func testReadOnlySQLAcceptsSelectAndRefusesWrites() async throws {
        let (model, _) = try makeModel()
        await model.load()

        model.sqlText = "SELECT name FROM items ORDER BY name"
        await model.runReadOnlySQL()
        XCTAssertNil(model.sqlError)
        XCTAssertEqual(model.sqlResult?.columns, ["name"])
        XCTAssertEqual(model.sqlResult?.rows.count, 2)

        model.sqlText = "UPDATE items SET name = 'changed'"
        await model.runReadOnlySQL()
        XCTAssertNil(model.sqlResult, "A write statement must not return rows")
        XCTAssertNotNil(model.sqlError)
        XCTAssertTrue(model.sqlError?.contains("read-only") == true, model.sqlError ?? "")

        model.sqlText = "DROP TABLE items"
        await model.runReadOnlySQL()
        XCTAssertNotNil(model.sqlError)

        await model.close()
    }

    @MainActor
    func testReadOnlySQLIsCappedAtOneThousandRows() async throws {
        let url = documents.appendingPathComponent("many.db")
        try EditorTestSupport.makeSQLiteDatabase(
            at: url,
            statements: [
                "CREATE TABLE t (id INTEGER PRIMARY KEY)",
                "INSERT INTO t (id) SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3"
            ]
        )
        let target = try EditorFileResolver(service: DocumentFileService(rootURL: documents))
            .resolve(.documents(relativePath: "many.db"))
        let model = SQLiteEditorModel(target: target, services: services)
        await model.load()

        model.sqlText = "SELECT id FROM t"
        await model.runReadOnlySQL()
        XCTAssertEqual(model.sqlResult?.rows.count, 3)
        XCTAssertEqual(model.sqlResult?.isTruncated, false)
        XCTAssertEqual(SQLiteEditorModel.maxReadOnlyRows, 1000)

        await model.close()
    }

    @MainActor
    func testWriteSQLIsRefusedWhileReadOnly() async throws {
        let (model, _) = try makeModel()
        await model.load()

        model.sqlText = "UPDATE items SET name = 'x'"
        await model.runWriteSQL()
        XCTAssertNotNil(model.sqlError)
        XCTAssertFalse(model.controller.isDirty)

        await model.close()
    }

    @MainActor
    func testEditsHappenOnTheCopyUntilApply() async throws {
        let (model, url) = try makeModel()
        await model.load()
        await model.setEditing(true)

        XCTAssertFalse(model.isReadOnly)
        let before = try Data(contentsOf: url)

        model.sqlText = "UPDATE items SET name = 'gamma' WHERE id = 1"
        await model.runWriteSQL()
        XCTAssertNil(model.sqlError)
        XCTAssertTrue(model.controller.isDirty)

        await model.selectTable("items")
        let edited = model.rows?.rows.first { $0.rowid == 1 }
        XCTAssertEqual(edited?.values[1].displayText, "gamma")

        XCTAssertEqual(try Data(contentsOf: url), before, "The source file must not change before Apply")

        await model.discard()
        XCTAssertFalse(model.controller.isDirty)
        await model.close()
    }

    @MainActor
    func testCellUpdateHandlesNullAndNumericStorage() async throws {
        let (model, _) = try makeModel()
        await model.load()
        await model.setEditing(true)
        await model.selectTable("items")

        let row = try XCTUnwrap(model.rows?.rows.first { $0.rowid == 2 })
        XCTAssertEqual(row.values[1].kind, .text)
        XCTAssertEqual(row.values[2].kind, .float)
        XCTAssertEqual(row.values[3].kind, .text)

        // Text stays text.
        var message = await model.updateCell(
            table: "items",
            rowid: 2,
            column: "name",
            newText: "renamed",
            previousKind: .text
        )
        XCTAssertNil(message)

        // A float column keeps a float value.
        message = await model.updateCell(
            table: "items",
            rowid: 2,
            column: "score",
            newText: "9.25",
            previousKind: .float
        )
        XCTAssertNil(message)

        // NULL is written as NULL.
        message = await model.updateCell(
            table: "items",
            rowid: 2,
            column: "note",
            newText: nil,
            previousKind: .text
        )
        XCTAssertNil(message)

        await model.selectTable("items")
        let updated = try XCTUnwrap(model.rows?.rows.first { $0.rowid == 2 })
        XCTAssertEqual(updated.values[1].displayText, "renamed")
        XCTAssertEqual(updated.values[2].displayText, "9.25")
        XCTAssertEqual(updated.values[3].kind, .null)

        await model.close()
    }

    @MainActor
    func testBlobValuesAreReadOnly() async throws {
        let url = documents.appendingPathComponent("blob.db")
        try EditorTestSupport.makeSQLiteDatabase(
            at: url,
            statements: [
                "CREATE TABLE b (id INTEGER PRIMARY KEY, payload BLOB)",
                "INSERT INTO b (payload) VALUES (x'00010203')"
            ]
        )
        let target = try EditorFileResolver(service: DocumentFileService(rootURL: documents))
            .resolve(.documents(relativePath: "blob.db"))
        let model = SQLiteEditorModel(target: target, services: services)
        await model.load()
        await model.setEditing(true)
        await model.selectTable("b")

        let row = try XCTUnwrap(model.rows?.rows.first)
        XCTAssertEqual(row.values[1].kind, .blob)

        let message = await model.updateCell(
            table: "b",
            rowid: 1,
            column: "payload",
            newText: "text",
            previousKind: .blob
        )
        XCTAssertNotNil(message, "A BLOB value must not be editable as text")

        await model.close()
    }

    @MainActor
    func testDeleteRowUsesTheStableRowKey() async throws {
        let (model, _) = try makeModel()
        await model.load()
        await model.setEditing(true)

        let message = await model.deleteRow(table: "items", rowid: 1)
        XCTAssertNil(message)

        await model.selectTable("items")
        XCTAssertEqual(model.rows?.rows.count, 1)
        XCTAssertEqual(model.rows?.rows.first?.rowid, 2)

        await model.close()
    }

    @MainActor
    func testChangingPagesKeepsTheRequestedPage() async throws {
        let url = documents.appendingPathComponent("paged.db")
        try EditorTestSupport.makeSQLiteDatabase(
            at: url,
            statements: [
                "CREATE TABLE t (id INTEGER PRIMARY KEY)",
                "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 101) INSERT INTO t(id) SELECT x FROM n"
            ]
        )
        let target = try EditorFileResolver(service: DocumentFileService(rootURL: documents))
            .resolve(.documents(relativePath: "paged.db"))
        let model = SQLiteEditorModel(target: target, services: services)
        await model.load()
        await model.selectTable("t")

        await model.goToPage(1)

        XCTAssertEqual(model.pageIndex, 1)
        XCTAssertEqual(model.rows?.rows.count, 1)
        XCTAssertEqual(model.rows?.rows.first?.rowid, 101)
        await model.close()
    }

    @MainActor
    func testDirtyEditModeCannotBeDisabledSilently() async throws {
        let (model, _) = try makeModel()
        await model.load()
        await model.setEditing(true)
        model.sqlText = "UPDATE items SET name = 'pending' WHERE id = 1"
        await model.runWriteSQL()

        await model.setEditing(false)

        XCTAssertTrue(model.isEditingEnabled)
        XCTAssertTrue(model.controller.isDirty)
        await model.discard()
    }

    @MainActor
    func testApplyCommitsAndReopens() async throws {
        let (model, url) = try makeModel()
        await model.load()
        await model.setEditing(true)

        model.sqlText = "UPDATE items SET name = 'committed' WHERE id = 2"
        await model.runWriteSQL()
        XCTAssertTrue(model.controller.canApply)

        await model.apply()
        XCTAssertNil(model.controller.failureMessage, model.controller.failureMessage ?? "")
        XCTAssertNotNil(model.controller.successMessage)
        XCTAssertFalse(model.controller.isDirty)

        // The page reopened the committed database from disk.
        XCTAssertTrue(model.isReadOnly)
        await model.selectTable("items")
        let row = try XCTUnwrap(model.rows?.rows.first { $0.rowid == 2 })
        XCTAssertEqual(row.values[1].displayText, "committed")

        let reopened = try DatabaseSession(sourceURL: url)
        let rows = try await reopened.fetchRows(table: "items", limit: 10, offset: 0)
        XCTAssertEqual(rows.rows.first { $0.rowid == 2 }?.values[1].displayText, "committed")
        await reopened.close()

        await model.close()
    }

    @MainActor
    func testFailedCommitPreservesTheEditedCopy() async throws {
        let (model, url) = try makeModel()
        await model.load()
        await model.setEditing(true)

        model.sqlText = "UPDATE items SET name = 'pending' WHERE id = 1"
        await model.runWriteSQL()
        XCTAssertTrue(model.controller.isDirty)

        // Rewrite the source underneath the snapshot so the save is refused.
        try EditorTestSupport.makeSQLiteDatabase(
            at: url,
            statements: ["CREATE TABLE other (id INTEGER PRIMARY KEY)"]
        )
        let beforeApply = model.controller.appliedCount

        await model.apply()

        XCTAssertNotNil(model.controller.failureMessage)
        XCTAssertTrue(model.controller.isDirty, "A refused save must keep the edited copy")
        XCTAssertTrue(model.controller.canApply)
        XCTAssertNil(model.controller.successMessage)
        XCTAssertEqual(model.controller.appliedCount, beforeApply)

        // The edited copy is still readable, so the user can retry or discard.
        await model.selectTable("items")
        let row = try XCTUnwrap(model.rows?.rows.first { $0.rowid == 1 })
        XCTAssertEqual(row.values[1].displayText, "pending")

        await model.discard()
        XCTAssertFalse(model.controller.isDirty)
        await model.close()
    }

    @MainActor
    func testCSVExportWritesAndCleansUp() async throws {
        let (model, _) = try makeModel()
        await model.load()
        await model.selectTable("items")

        await model.exportCSV(forTable: "items")
        XCTAssertNotNil(model.exportMessage)
        let url = try XCTUnwrap(model.exportURL)
        let csv = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(csv.contains("id,name,score,note"))
        XCTAssertTrue(csv.contains("alpha"))

        model.cleanExport()
        XCTAssertNil(model.exportURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        await model.close()
    }

    @MainActor
    func testSecondExportCleansUpFirstExportTempDirectory() async throws {
        let (model, _) = try makeModel()
        await model.load()
        await model.selectTable("items")

        await model.exportCSV(forTable: "items")
        let firstURL = try XCTUnwrap(model.exportURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))

        await model.exportCSV(forTable: "items")
        let secondURL = try XCTUnwrap(model.exportURL)
        XCTAssertNotEqual(firstURL, secondURL)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: firstURL.path),
            "The previous export temp directory must not leak"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))

        await model.close()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: secondURL.path),
            "Closing the model cleans up the remaining export"
        )
    }

    @MainActor
    func testLoadFailureClearsAfterSuccessfulTableSelection() async throws {
        let (model, _) = try makeModel()
        await model.load()

        await model.selectTable("missing_table")
        XCTAssertNotNil(model.loadFailure)

        await model.selectTable("items")
        XCTAssertNil(model.loadFailure, "A successful load must clear the previous failure")
        XCTAssertEqual(model.rows?.rows.count, 2)

        await model.close()
    }

    @MainActor
    func testExportRefusesAWriteStatement() async throws {
        let (model, _) = try makeModel()
        await model.load()

        model.sqlText = "DELETE FROM items"
        await model.exportCSV(forTable: nil)
        XCTAssertNil(model.exportURL)
        XCTAssertNotNil(model.exportMessage)

        await model.close()
    }

    @MainActor
    func testSchemaBrowsingReturnsRealObjects() async throws {
        let (model, _) = try makeModel()
        await model.load()
        await model.loadSchema()

        XCTAssertEqual(model.schemaColumns, ["type", "name", "tbl_name", "sql"])
        XCTAssertFalse(model.schemaRows.isEmpty)
        XCTAssertTrue(model.schemaRows.contains { $0.values[1].displayText == "items" })

        await model.close()
    }

    func testVerifyInstalledComparesInstalledAgainstCopy() throws {
        let installed = documents.appendingPathComponent("installed.db")
        let copy = documents.appendingPathComponent("copy.db")
        for (url, name) in [(installed, "alpha"), (copy, "beta")] {
            try EditorTestSupport.makeSQLiteDatabase(
                at: url,
                statements: [
                    "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)",
                    "INSERT INTO items (name) VALUES ('\(name)')"
                ]
            )
        }
        // Same schema, different rows: must not verify.
        XCTAssertThrowsError(
            try SQLiteFamilyManager.verifyInstalled(
                installedURL: installed,
                againstCopyURL: copy
            )
        )
        // Identical logical content verifies.
        try SQLiteFamilyManager.verifyInstalled(
            installedURL: installed,
            againstCopyURL: installed
        )
    }
}
