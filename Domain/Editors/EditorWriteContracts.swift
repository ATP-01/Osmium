//
//  EditorWriteContracts.swift
//  Osmium
//
//  Narrow transactional write, generation stamp, and Osmium journal/version backup
//  contracts shared by the viewing and editing engines.
//

import Foundation

public enum EditorError: Error, Sendable, Equatable, LocalizedError {
    case invalidInput(String)
    case readOnlyDocument(String)
    case unsupportedFormat(String)
    case sizeLimitExceeded(limitBytes: Int, actualBytes: Int)
    case nodeBudgetExceeded(limit: Int)
    case fractionalDateUnsupportedInXML
    case fileNotFound(String)
    case notARegularFile(String)
    case fileLocked(String)
    case generationChanged(String)
    case outOfRange(offset: UInt64, length: Int, fileSize: UInt64)
    case shortRead(expected: Int, actual: Int)
    case readPastEnd(offset: UInt64, fileSize: UInt64)
    case posixFailure(operation: String, code: Int32, message: String)
    case encodingFailed(String)
    case serializationFailed(String)
    case verificationFailed(String)
    case rollbackFailed(original: String, rollback: String)
    case sqliteError(code: Int32, message: String)
    case sqliteHotJournal(String)
    case sqliteSourceChanged(String)
    case sqliteIntegrityFailed(String)
    case sqliteReadOnlyRequired(String)
    case invalidMachO(String)
    case inspectorInvalidManifest(String)
    case inspectorScriptError(String)
    case inspectorTimedOut(TimeInterval)
    case inspectorUnavailable(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let detail): return detail
        case .readOnlyDocument(let detail): return detail
        case .unsupportedFormat(let detail): return detail
        case .sizeLimitExceeded(let limit, let actual):
            return "Content size (\(actual) bytes) exceeds the limit (\(limit) bytes)."
        case .nodeBudgetExceeded(let limit):
            return "Property list exceeds the maximum editable node budget (\(limit))."
        case .fractionalDateUnsupportedInXML:
            return "XML property lists only store whole-second dates; saving would round fractional seconds."
        case .fileNotFound(let path): return "File not found: \(path)"
        case .notARegularFile(let path): return "Not a regular file: \(path)"
        case .fileLocked(let path): return "Another process holds a lock on \(path)."
        case .generationChanged(let detail): return detail
        case .outOfRange(let offset, let length, let fileSize):
            return "Byte range [\(offset), \(offset)+\(length)) is outside file size \(fileSize)."
        case .shortRead(let expected, let actual):
            return "Short read: expected \(expected) bytes, got \(actual)."
        case .readPastEnd(let offset, let fileSize):
            return "Read offset \(offset) is past end of file (\(fileSize) bytes)."
        case .posixFailure(let op, let code, let message):
            return "\(op) failed (errno \(code)): \(message)"
        case .encodingFailed(let detail): return detail
        case .serializationFailed(let detail): return detail
        case .verificationFailed(let detail): return detail
        case .rollbackFailed(let original, let rollback):
            return "Write failed (\(original)) and rollback failed (\(rollback))."
        case .sqliteError(let code, let message):
            return "SQLite error (\(code)): \(message)"
        case .sqliteHotJournal(let detail): return detail
        case .sqliteSourceChanged(let detail): return detail
        case .sqliteIntegrityFailed(let detail): return detail
        case .sqliteReadOnlyRequired(let detail): return detail
        case .invalidMachO(let detail): return detail
        case .inspectorInvalidManifest(let detail): return detail
        case .inspectorScriptError(let detail): return detail
        case .inspectorTimedOut(let seconds):
            return "Inspector script exceeded the \(Int(seconds))s execution time limit."
        case .inspectorUnavailable(let detail): return detail
        case .cancelled: return "Operation cancelled."
        }
    }
}

/// Stable regular-file identity and content stamp captured from `stat`/`fstat`.
/// Matches WQ Files' `wq_file_version` / `wqh_stat_matches` semantics.
public struct FileGenerationStamp: Codable, Sendable, Hashable {
    public let device: Int64
    public let inode: UInt64
    public let size: UInt64
    public let modifiedSeconds: Int64
    public let modifiedNanoseconds: Int64

    public init(
        device: Int64,
        inode: UInt64,
        size: UInt64,
        modifiedSeconds: Int64,
        modifiedNanoseconds: Int64
    ) {
        self.device = device
        self.inode = inode
        self.size = size
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
    }

    public func sameObject(as other: FileGenerationStamp) -> Bool {
        device == other.device && inode == other.inode
    }
}

/// Additional member captured alongside a primary file in a version manifest
/// (for example SQLite `-wal` / `-journal` companions).
public struct EditorBackupEntry: Sendable, Hashable {
    public let relativePath: String
    public let existed: Bool
    public let data: Data?

    public init(relativePath: String, existed: Bool, data: Data?) {
        self.relativePath = relativePath
        self.existed = existed
        self.data = data
    }
}

public struct EditorWriteContext: Sendable, Hashable {
    public let assetID: String
    public let relativePath: String
    public let taskID: UUID
    public let note: String?

    public init(
        assetID: String,
        relativePath: String,
        taskID: UUID = UUID(),
        note: String? = nil
    ) {
        self.assetID = assetID
        self.relativePath = relativePath
        self.taskID = taskID
        self.note = note
    }

    public static func forFileURL(_ url: URL, taskID: UUID = UUID(), note: String? = nil) -> EditorWriteContext {
        let standardized = url.standardizedFileURL.path
        return EditorWriteContext(
            assetID: "editor-file:\(standardized)",
            relativePath: url.lastPathComponent,
            taskID: taskID,
            note: note
        )
    }
}

public struct EditorPreparedTransaction: Sendable, Hashable {
    public let transactionID: UUID
    public let taskID: UUID
    public let assetID: String
    public let backupVersionID: UUID
    public let backupBlobDigest: String?
    public let beforeExisted: Bool
    public let beforeHash: String?
    public let beforeBytes: Int64
    public let expectedAfterDigest: String?
    public let expectedAfterBytes: Int64

    public init(
        transactionID: UUID,
        taskID: UUID,
        assetID: String,
        backupVersionID: UUID,
        backupBlobDigest: String?,
        beforeExisted: Bool,
        beforeHash: String?,
        beforeBytes: Int64,
        expectedAfterDigest: String?,
        expectedAfterBytes: Int64
    ) {
        self.transactionID = transactionID
        self.taskID = taskID
        self.assetID = assetID
        self.backupVersionID = backupVersionID
        self.backupBlobDigest = backupBlobDigest
        self.beforeExisted = beforeExisted
        self.beforeHash = beforeHash
        self.beforeBytes = beforeBytes
        self.expectedAfterDigest = expectedAfterDigest
        self.expectedAfterBytes = expectedAfterBytes
    }
}

public struct EditorCommitReceipt: Sendable, Hashable {
    public let transactionID: UUID
    public let taskID: UUID
    public let backupVersionID: UUID
    public let committedVersionID: UUID
    public let verifiedHash: String?
    public let verifiedBytes: Int64

    public init(
        transactionID: UUID,
        taskID: UUID,
        backupVersionID: UUID,
        committedVersionID: UUID,
        verifiedHash: String?,
        verifiedBytes: Int64
    ) {
        self.transactionID = transactionID
        self.taskID = taskID
        self.backupVersionID = backupVersionID
        self.committedVersionID = committedVersionID
        self.verifiedHash = verifiedHash
        self.verifiedBytes = verifiedBytes
    }
}

/// Narrow interface for composing editor write engines (Hex in-place patch,
/// SQLite transactional install/restore, DocumentCodec save) with Osmium's
/// `BlobStoreProtocol`, `VersionStoreProtocol`, and `JournalStoreProtocol`.
public protocol EditorJournalBridge: Sendable {
    func prepareBackupAndJournal(
        context: EditorWriteContext,
        primaryBeforeData: Data?,
        companionBeforeEntries: [EditorBackupEntry],
        targetData: Data?,
        backupDirection: VersionDirection
    ) async throws -> EditorPreparedTransaction

    func markWriting(transactionID: UUID) async throws
    func markVerifying(transactionID: UUID) async throws

    func completeTransaction(
        _ prepared: EditorPreparedTransaction,
        context: EditorWriteContext,
        committedData: Data?,
        companionAfterEntries: [EditorBackupEntry],
        commitDirection: VersionDirection
    ) async throws -> EditorCommitReceipt

    func failTransaction(
        _ prepared: EditorPreparedTransaction,
        errorMessage: String,
        needsManualResolution: Bool
    ) async
}

/// Narrow transactional write interface for whole-document saves (Plist / Text).
public protocol EditorDocumentWriter: Sendable {
    func saveDocumentData(
        _ data: Data,
        to targetURL: URL,
        expectedGeneration: FileGenerationStamp?,
        context: EditorWriteContext
    ) async throws -> (generation: FileGenerationStamp, receipt: EditorCommitReceipt)
}
