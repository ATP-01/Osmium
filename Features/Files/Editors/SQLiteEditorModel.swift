import Foundation
import Observation

/// SQLite viewer/editor.
///
/// Opens a consistent snapshot (main file plus `-wal`) in a private copy, so browsing never
/// touches the live database. Editing is explicit and happens only in that copy; Apply
/// commits the file family through `DatabaseSession.save`, which re-checks the source
/// state, runs an integrity check, installs the copy and verifies.
@MainActor
@Observable
public final class SQLiteEditorModel {
    public static let rowsPerPage = 100
    public static let maxReadOnlyRows = 1000

    public let target: EditorFileTarget

    public private(set) var isLoading = false
    public private(set) var loadFailure: String?
    public private(set) var session: DatabaseSession?
    public private(set) var objects: [SQLiteTableInfo] = []
    public private(set) var schemaColumns: [String] = []
    public private(set) var schemaRows: [SQLiteRowRecord] = []
    public private(set) var selectedTable: String?
    public private(set) var rows: SQLiteQueryResult?
    public private(set) var pageIndex = 0
    public private(set) var isEditingEnabled = false
    public private(set) var copiedWAL = false
    public private(set) var hasStableSourceState = true

    public var sqlText = ""
    public private(set) var sqlResult: SQLiteQueryResult?
    public private(set) var sqlError: String?
    public private(set) var operationMessage: String?
    public private(set) var exportMessage: String?
    public private(set) var exportURL: URL?

    public let controller = EditorDraftController()
    private var pendingSaveWarning: String?

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public var selectedObject: SQLiteTableInfo? {
        guard let selectedTable else { return nil }
        return objects.first { $0.name == selectedTable }
    }

    public var pageCount: Int {
        if let object = selectedObject, let count = object.rowCount {
            guard count > 0 else { return 1 }
            return Int((count + Int64(Self.rowsPerPage) - 1) / Int64(Self.rowsPerPage))
        }
        // Row count unknown (e.g. a view): a full page implies there may be
        // a next one, so Next stays enabled until a short page proves the end.
        let currentPageIsFull = (rows?.rows.count ?? 0) >= Self.rowsPerPage
        return pageIndex + (currentPageIsFull ? 2 : 1)
    }

    public var isReadOnly: Bool { !isEditingEnabled }

    // MARK: - Session lifecycle

    public func load() async {
        isLoading = true
        loadFailure = nil
        defer { isLoading = false }
        _ = try? await openFreshSession()
    }

    /// Reopens the database from disk. When `rethrow` is true a failure propagates to the
    /// caller, so a post-commit reopen can never be mistaken for a successful Apply.
    @discardableResult
    private func openFreshSession(rethrow: Bool = false, resetDraft: Bool = true) async throws -> Bool {
        do {
            let created = try DatabaseSession(sourceURL: target.url)
            session = created
            copiedWAL = created.copiedWAL
            hasStableSourceState = await created.currentSourceState() != nil
            isEditingEnabled = await created.isEditingEnabled()
            objects = try await created.listObjects()
            schemaColumns = []
            schemaRows = []
            rows = nil
            selectedTable = nil
            pageIndex = 0
            sqlResult = nil
            sqlError = nil
            operationMessage = nil
            if resetDraft {
                controller.reset()
                controller.markBaseline()
            }
            loadFailure = nil
            return true
        } catch {
            session = nil
            objects = []
            loadFailure = editorErrorText(error)
            if rethrow { throw error }
            return false
        }
    }

    public func close() async {
        cleanExport()
        await session?.close()
        session = nil
    }

    // MARK: - Browsing

    public func selectTable(_ name: String?, resettingPage: Bool = true) async {
        selectedTable = name
        if resettingPage { pageIndex = 0 }
        rows = nil
        guard let name, let session else { return }
        do {
            rows = try await session.fetchRows(
                table: name,
                limit: Self.rowsPerPage,
                offset: pageIndex * Self.rowsPerPage
            )
            loadFailure = nil
        } catch {
            rows = nil
            loadFailure = editorErrorText(error)
        }
    }

    public func goToPage(_ index: Int) async {
        guard let selectedTable else { return }
        let clamped = min(max(0, index), max(0, pageCount - 1))
        guard clamped != pageIndex else { return }
        pageIndex = clamped
        await selectTable(selectedTable, resettingPage: false)
    }

    public func loadSchema() async {
        guard let session else { return }
        do {
            let result = try await session.executeReadOnlyQuery(
                "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE type IN ('table','view','index','trigger') ORDER BY type, name",
                limit: Self.maxReadOnlyRows
            )
            schemaColumns = result.columns
            schemaRows = result.rows
            loadFailure = nil
        } catch {
            schemaColumns = []
            schemaRows = []
            loadFailure = editorErrorText(error)
        }
    }

    // MARK: - Read-only SQL

    public func runReadOnlySQL() async {
        guard let session else { return }
        sqlError = nil
        sqlResult = nil
        do {
            let result = try await session.executeReadOnlyQuery(sqlText, limit: Self.maxReadOnlyRows)
            sqlResult = result
            operationMessage = result.isTruncated
                ? String(
                    format: NSLocalizedString("editor.sqlite.sql.truncated", comment: ""),
                    Self.maxReadOnlyRows
                )
                : nil
        } catch {
            sqlError = editorErrorText(error)
        }
    }

    public func runWriteSQL() async {
        guard !controller.isApplying else {
            sqlError = NSLocalizedString("editor.commit.in_progress", comment: "")
            return
        }
        guard let session, isEditingEnabled else {
            sqlError = NSLocalizedString("editor.sqlite.write.disabled", comment: "")
            return
        }
        sqlError = nil
        do {
            let changed = try await session.executeWriteSQL(sqlText)
            operationMessage = String(
                format: NSLocalizedString("editor.sqlite.write.changed", comment: ""),
                changed
            )
            controller.updateExternalDirty(await session.isDirty())
            await refreshAfterMutation()
        } catch {
            sqlError = editorErrorText(error)
        }
    }

    // MARK: - Row editing (stable rowid only)

    public func updateCell(
        table: String,
        rowid: Int64,
        column: String,
        newText: String?,
        previousKind: SQLiteColumnKind
    ) async -> String? {
        guard !controller.isApplying else {
            return NSLocalizedString("editor.commit.in_progress", comment: "")
        }
        guard let session else { return NSLocalizedString("editor.sqlite.not_loaded", comment: "") }
        guard isEditingEnabled else {
            return NSLocalizedString("editor.sqlite.write.disabled", comment: "")
        }
        guard previousKind.isEditableAsText else {
            return NSLocalizedString("editor.sqlite.cell.readonly", comment: "")
        }
        do {
            try await session.updateCell(
                table: table,
                rowid: rowid,
                column: column,
                newText: newText,
                previousKind: previousKind
            )
            controller.updateExternalDirty(await session.isDirty())
            await refreshAfterMutation()
            return nil
        } catch {
            return editorErrorText(error)
        }
    }

    public func deleteRow(table: String, rowid: Int64) async -> String? {
        guard !controller.isApplying else {
            return NSLocalizedString("editor.commit.in_progress", comment: "")
        }
        guard let session, isEditingEnabled else {
            return NSLocalizedString("editor.sqlite.write.disabled", comment: "")
        }
        do {
            try await session.deleteRow(table: table, rowid: rowid)
            controller.updateExternalDirty(await session.isDirty())
            await refreshAfterMutation()
            return nil
        } catch {
            return editorErrorText(error)
        }
    }

    private func refreshAfterMutation() async {
        guard let session else { return }
        do {
            objects = try await session.listObjects()
            if let selectedTable {
                rows = try await session.fetchRows(
                    table: selectedTable,
                    limit: Self.rowsPerPage,
                    offset: pageIndex * Self.rowsPerPage
                )
            }
            loadFailure = nil
        } catch {
            loadFailure = editorErrorText(error)
        }
    }

    // MARK: - Editing mode

    public func setEditing(_ enabled: Bool) async {
        guard let session, !controller.isApplying else { return }
        guard enabled || !controller.isDirty else { return }
        do {
            try await session.setEditingEnabled(enabled)
            isEditingEnabled = await session.isEditingEnabled()
            loadFailure = nil
            if !enabled {
                // Leaving edit mode discards the private copy's changes.
                await session.close()
                _ = try? await openFreshSession()
            }
        } catch {
            loadFailure = editorErrorText(error)
        }
    }

    // MARK: - CSV export

    public func exportCSV(forTable name: String?) async {
        guard let session else { return }
        // Remove the previous export's temp directory instead of leaking it.
        cleanExport()
        exportMessage = nil
        exportURL = nil
        let sql: String
        if let name {
            sql = "SELECT * FROM \(SQLiteFamilyManager.quoteIdentifier(name))"
        } else {
            let trimmed = sqlText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                exportMessage = NSLocalizedString("editor.sqlite.export.no_sql", comment: "")
                return
            }
            sql = trimmed
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-sqlite-export-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let base = (name ?? "query").replacingOccurrences(of: "/", with: "_")
            let destination = directory.appendingPathComponent("\(base).csv")
            try await session.exportCSV(sql: sql, to: destination, isCancelled: nil)
            exportURL = destination
            exportMessage = String(
                format: NSLocalizedString("editor.sqlite.export.done", comment: ""),
                destination.lastPathComponent
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            exportMessage = editorErrorText(error)
        }
    }

    public func cleanExport() {
        guard let exportURL else { return }
        try? FileManager.default.removeItem(at: exportURL.deletingLastPathComponent())
        self.exportURL = nil
        exportMessage = nil
    }

    // MARK: - Apply / discard

    public func discard() async {
        guard !controller.isApplying else { return }
        await session?.close()
        session = nil
        controller.failureMessage = nil
        controller.successMessage = nil
        _ = try? await openFreshSession()
    }

    public func apply() async {
        guard controller.canApply, let session else { return }

        await controller.commit({
            let receipt = try await PrivilegedDirectoryAccess.withAncestorLease(
                forFileAt: target.url,
                isInsideDocuments: target.isInsideDocuments
            ) {
                try await session.save(
                    backupRootURL: nil,
                    context: target.writeContext(note: "SQLite transactional save"),
                    journalBridge: services.journalBridge
                )
            }
            // The save already verified the installed database read-only.
            // A restat mismatch or journal failure after that point is a
            // saved-with-warning, never a plain failure that traps the
            // draft as dirty.
            if let journalError = receipt.journalErrorMessage {
                self.pendingSaveWarning = String(
                    format: NSLocalizedString(
                        "editor.sqlite.saved_journal_failed",
                        comment: ""
                    ),
                    journalError
                )
            } else if SQLiteFamilyManager.sourceState(at: target.url)
                        != receipt.newSourceState {
                self.pendingSaveWarning = NSLocalizedString(
                    "editor.sqlite.saved_restat_changed",
                    comment: ""
                )
            }
            return receipt.commitReceipt
        }, reopen: { [weak self] in
            guard let self else { return }
            // Reopen from disk; a failure here must surface instead of looking like a
            // successful commit.
            await session.close()
            try await self.openFreshSession(rethrow: true, resetDraft: false)
        })
        if !controller.isDirty, let pendingSaveWarning {
            controller.failureMessage = pendingSaveWarning
            controller.successMessage = nil
        }
        pendingSaveWarning = nil
    }
}
