//
//  DatabaseSessionModels.swift
//  Osmium
//
//  Domain models for SQLite WAL file-family snapshotting, inspection, editing,
//  transactional save, and companion sidecar restore.
//

import Foundation

public struct SQLiteSourceState: Codable, Sendable, Equatable, Hashable {
    public let main: FileGenerationStamp
    public let wal: FileGenerationStamp?

    public init(main: FileGenerationStamp, wal: FileGenerationStamp?) {
        self.main = main
        self.wal = wal
    }
}

public enum SQLiteObjectKind: String, Codable, Sendable, Hashable {
    case table
    case view
}

public struct SQLiteTableInfo: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let kind: SQLiteObjectKind
    public let rowCount: Int64?
    public let rowidAlias: String?
    public let columns: [String]

    public init(
        name: String,
        kind: SQLiteObjectKind,
        rowCount: Int64?,
        rowidAlias: String?,
        columns: [String]
    ) {
        self.name = name
        self.kind = kind
        self.rowCount = rowCount
        self.rowidAlias = rowidAlias
        self.columns = columns
    }
}

public enum SQLiteColumnKind: Int32, Codable, Sendable, Hashable {
    case integer = 1
    case float = 2
    case text = 3
    case blob = 4
    case null = 5
    case textRaw = 0x100
    case textTruncated = 0x200

    public var isEditableAsText: Bool {
        switch self {
        case .integer, .float, .text, .null:
            return true
        case .blob, .textRaw, .textTruncated:
            return false
        }
    }
}

public struct SQLiteCellValue: Sendable, Equatable {
    public let kind: SQLiteColumnKind
    public let displayText: String
    public let rawTextBytes: Data?
    public let blobBytes: Data?
    public let isBinaryPlist: Bool
    public let totalByteCount: Int

    public init(
        kind: SQLiteColumnKind,
        displayText: String,
        rawTextBytes: Data? = nil,
        blobBytes: Data? = nil,
        isBinaryPlist: Bool = false,
        totalByteCount: Int = 0
    ) {
        self.kind = kind
        self.displayText = displayText
        self.rawTextBytes = rawTextBytes
        self.blobBytes = blobBytes
        self.isBinaryPlist = isBinaryPlist
        self.totalByteCount = totalByteCount
    }

    public var isEditableAsText: Bool {
        kind.isEditableAsText
    }
}

public struct SQLiteRowRecord: Sendable, Equatable {
    public let rowid: Int64?
    public let values: [SQLiteCellValue]

    public init(rowid: Int64?, values: [SQLiteCellValue]) {
        self.rowid = rowid
        self.values = values
    }
}

public struct SQLiteQueryResult: Sendable, Equatable {
    public let columns: [String]
    public let rows: [SQLiteRowRecord]
    public let isTruncated: Bool

    public init(columns: [String], rows: [SQLiteRowRecord], isTruncated: Bool) {
        self.columns = columns
        self.rows = rows
        self.isTruncated = isTruncated
    }
}

public struct SQLiteSaveReceipt: Sendable, Equatable {
    public let newSourceState: SQLiteSourceState
    public let backupDirectoryURL: URL?
    public let logicalBackupMainURL: URL?
    public let commitReceipt: EditorCommitReceipt?
    /// Set when the database was installed and verified but the journal /
    /// version record could not be completed. The save still counts as
    /// saved; this is surfaced instead of reporting a plain failure.
    public let journalErrorMessage: String?

    public init(
        newSourceState: SQLiteSourceState,
        backupDirectoryURL: URL?,
        logicalBackupMainURL: URL?,
        commitReceipt: EditorCommitReceipt? = nil,
        journalErrorMessage: String? = nil
    ) {
        self.newSourceState = newSourceState
        self.backupDirectoryURL = backupDirectoryURL
        self.logicalBackupMainURL = logicalBackupMainURL
        self.commitReceipt = commitReceipt
        self.journalErrorMessage = journalErrorMessage
    }
}

public struct SQLiteFamilyRestoreReceipt: Sendable, Equatable {
    public let restoredMainURL: URL
    public let resetSidecars: [String]
    public let archivedLiveSidecars: [URL]
    public let commitReceipt: EditorCommitReceipt?

    public init(
        restoredMainURL: URL,
        resetSidecars: [String],
        archivedLiveSidecars: [URL],
        commitReceipt: EditorCommitReceipt? = nil
    ) {
        self.restoredMainURL = restoredMainURL
        self.resetSidecars = resetSidecars
        self.archivedLiveSidecars = archivedLiveSidecars
        self.commitReceipt = commitReceipt
    }
}

public protocol DatabaseSessionProtocol: Sendable {
    var sourceURL: URL { get }
    var copiedWAL: Bool { get }
    func currentSourceState() async -> SQLiteSourceState?
    func isEditingEnabled() async -> Bool
    func isDirty() async -> Bool
    func revisionGeneration() async -> Int
    func setEditingEnabled(_ enabled: Bool) async throws
    func listObjects() async throws -> [SQLiteTableInfo]
    func fetchRows(table: String, limit: Int, offset: Int) async throws -> SQLiteQueryResult
    func fetchRowDetail(table: String, rowid: Int64) async throws -> SQLiteQueryResult
    func executeReadOnlyQuery(_ sql: String, limit: Int) async throws -> SQLiteQueryResult
    func updateCell(table: String, rowid: Int64, column: String, newText: String?, previousKind: SQLiteColumnKind) async throws
    func deleteRow(table: String, rowid: Int64) async throws
    func executeWriteSQL(_ sql: String) async throws -> Int64
    func exportCSV(sql: String, to destinationURL: URL, isCancelled: (@Sendable () -> Bool)?) async throws
    func save(
        backupRootURL: URL?,
        context: EditorWriteContext?,
        journalBridge: (any EditorJournalBridge)?
    ) async throws -> SQLiteSaveReceipt
    func close() async
}
