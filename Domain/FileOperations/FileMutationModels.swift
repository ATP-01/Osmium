import Foundation

public struct FileIdentity: Codable, Sendable, Hashable {
    public let device: Int32
    public let inode: UInt64
    public let fileType: UInt16

    public init(device: Int32, inode: UInt64, fileType: UInt16) {
        self.device = device
        self.inode = inode
        self.fileType = fileType
    }
}

public struct FileVersionStamp: Codable, Sendable, Hashable {
    public let device: Int32
    public let inode: UInt64
    public let size: Int64
    public let modifiedSec: Int
    public let modifiedNsec: Int
    public let changedSec: Int
    public let changedNsec: Int

    public init(
        device: Int32,
        inode: UInt64,
        size: Int64,
        modifiedSec: Int,
        modifiedNsec: Int,
        changedSec: Int,
        changedNsec: Int
    ) {
        self.device = device
        self.inode = inode
        self.size = size
        self.modifiedSec = modifiedSec
        self.modifiedNsec = modifiedNsec
        self.changedSec = changedSec
        self.changedNsec = changedNsec
    }
}

public enum FileConflictPolicy: String, Codable, Sendable, Hashable, CaseIterable {
    case fail
    case skip
    case rename
    case replace
    case merge
}

public struct FileMutationItemRequest: Sendable, Hashable {
    public let sourcePath: String
    public let expectedIdentity: FileIdentity?
    public let mergeIfDirectory: Bool

    public init(
        sourcePath: String,
        expectedIdentity: FileIdentity? = nil,
        mergeIfDirectory: Bool = false
    ) {
        self.sourcePath = sourcePath
        self.expectedIdentity = expectedIdentity
        self.mergeIfDirectory = mergeIfDirectory
    }
}

public enum FileBatchItemStatus: String, Codable, Sendable, Hashable {
    case succeeded
    case merged
    case skipped
    case failed
}

public struct FileBatchItemOutcome: Sendable, Hashable {
    public let sourcePath: String
    public let destinationPath: String?
    public let status: FileBatchItemStatus
    public let replacedCount: Int
    public let keptInSource: Bool
    public let error: FileOperationError?

    public init(
        sourcePath: String,
        destinationPath: String?,
        status: FileBatchItemStatus,
        replacedCount: Int = 0,
        keptInSource: Bool = false,
        error: FileOperationError? = nil
    ) {
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.status = status
        self.replacedCount = replacedCount
        self.keptInSource = keptInSource
        self.error = error
    }
}

public struct FileBatchMutationReport: Sendable, Hashable {
    public let outcomes: [FileBatchItemOutcome]
    public let succeededCount: Int
    public let failedCount: Int
    public let skippedCount: Int
    public let replacedCount: Int
    public let keptSourceDirectories: [String]
    public let transactionIDs: [UUID]
    public let backupVersionIDs: [UUID]
    public let firstError: FileOperationError?

    public init(
        outcomes: [FileBatchItemOutcome],
        succeededCount: Int,
        failedCount: Int,
        skippedCount: Int,
        replacedCount: Int,
        keptSourceDirectories: [String],
        transactionIDs: [UUID] = [],
        backupVersionIDs: [UUID] = [],
        firstError: FileOperationError?
    ) {
        self.outcomes = outcomes
        self.succeededCount = succeededCount
        self.failedCount = failedCount
        self.skippedCount = skippedCount
        self.replacedCount = replacedCount
        self.keptSourceDirectories = keptSourceDirectories
        self.transactionIDs = transactionIDs
        self.backupVersionIDs = backupVersionIDs
        self.firstError = firstError
    }
}

public struct FilePermissionsSnapshot: Codable, Sendable, Hashable {
    public let mode: UInt16
    public let rwxMode: UInt16
    public let specialBits: UInt16
    public let isImmutable: Bool
    public let uid: UInt32
    public let gid: UInt32
    public let identity: FileIdentity

    public init(
        mode: UInt16,
        rwxMode: UInt16,
        specialBits: UInt16,
        isImmutable: Bool,
        uid: UInt32,
        gid: UInt32,
        identity: FileIdentity
    ) {
        self.mode = mode
        self.rwxMode = rwxMode
        self.specialBits = specialBits
        self.isImmutable = isImmutable
        self.uid = uid
        self.gid = gid
        self.identity = identity
    }
}

public struct ExtendedAttributeEntry: Codable, Sendable, Hashable {
    public let name: String
    public let value: Data

    public init(name: String, value: Data) {
        self.name = name
        self.value = value
    }
}

public struct TrashItem: Codable, Sendable, Hashable, Identifiable {
    public var id: String { backupPath }
    public let backupPath: String
    public let originalPath: String
    public let unitPath: String
    public let unitStamp: String
    public let unitFileCount: Int
    public let deletedAt: Date
    public let size: UInt64
    public let backupVersionID: UUID?

    public init(
        backupPath: String,
        originalPath: String,
        unitPath: String,
        unitStamp: String,
        unitFileCount: Int,
        deletedAt: Date,
        size: UInt64,
        backupVersionID: UUID? = nil
    ) {
        self.backupPath = backupPath
        self.originalPath = originalPath
        self.unitPath = unitPath
        self.unitStamp = unitStamp
        self.unitFileCount = unitFileCount
        self.deletedAt = deletedAt
        self.size = size
        self.backupVersionID = backupVersionID
    }
}

public struct TrashMoveResult: Sendable, Hashable {
    public let unitPath: String
    public let unitStamp: String
    public let movedItems: [TrashItem]
    public let alsoDeletedCompanions: [String]
    public let backupVersionIDs: [UUID]

    public init(
        unitPath: String,
        unitStamp: String,
        movedItems: [TrashItem],
        alsoDeletedCompanions: [String] = [],
        backupVersionIDs: [UUID] = []
    ) {
        self.unitPath = unitPath
        self.unitStamp = unitStamp
        self.movedItems = movedItems
        self.alsoDeletedCompanions = alsoDeletedCompanions
        self.backupVersionIDs = backupVersionIDs
    }
}

public struct TrashScanReport: Sendable, Hashable {
    public let items: [TrashItem]
    public let warning: String?

    public init(items: [TrashItem], warning: String? = nil) {
        self.items = items
        self.warning = warning
    }
}

public struct TrashRestoreResult: Sendable, Hashable {
    public let restoredPath: String
    public let restoredCompanions: [String]
    public let createdParentDirectories: [String]
    public let commitVersionID: UUID?

    public init(
        restoredPath: String,
        restoredCompanions: [String] = [],
        createdParentDirectories: [String] = [],
        commitVersionID: UUID? = nil
    ) {
        self.restoredPath = restoredPath
        self.restoredCompanions = restoredCompanions
        self.createdParentDirectories = createdParentDirectories
        self.commitVersionID = commitVersionID
    }
}

/// Optional composition hook connecting file operations with Osmium's
/// content-addressed BlobStore, VersionStore, WriteTransactionJournal, and TaskCoordinator.
public struct FileTransactionContext: Sendable {
    public let blobStore: (any BlobStoreProtocol)?
    public let versionStore: (any VersionStoreProtocol)?
    public let journalStore: (any JournalStoreProtocol)?
    public let coordinator: TaskCoordinator?
    public let taskID: UUID
    public let note: String?

    public init(
        blobStore: (any BlobStoreProtocol)? = nil,
        versionStore: (any VersionStoreProtocol)? = nil,
        journalStore: (any JournalStoreProtocol)? = nil,
        coordinator: TaskCoordinator? = nil,
        taskID: UUID = UUID(),
        note: String? = nil
    ) {
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.journalStore = journalStore
        self.coordinator = coordinator
        self.taskID = taskID
        self.note = note
    }
}

public protocol FileMutationEngineProtocol: Sendable {
    func itemIdentity(at path: String) throws -> FileIdentity
    func moveBatch(
        items: [FileMutationItemRequest],
        toDirectory destinationDirectory: String,
        conflictPolicy: FileConflictPolicy,
        transactionContext: FileTransactionContext?
    ) async throws -> FileBatchMutationReport

    func copyBatch(
        items: [FileMutationItemRequest],
        toDirectory destinationDirectory: String,
        conflictPolicy: FileConflictPolicy,
        transactionContext: FileTransactionContext?
    ) async throws -> FileBatchMutationReport

    func permissionsSnapshot(at path: String) throws -> FilePermissionsSnapshot
    func setPermissions(
        at path: String,
        mode: UInt16,
        expectedIdentity: FileIdentity?
    ) async throws -> FilePermissionsSnapshot

    func setImmutable(
        at path: String,
        locked: Bool,
        expectedIdentity: FileIdentity?
    ) async throws -> FilePermissionsSnapshot

    func listExtendedAttributes(at path: String) throws -> [String]
    func getExtendedAttribute(at path: String, name: String) throws -> Data
    func setExtendedAttribute(
        at path: String,
        name: String,
        value: Data,
        expectedIdentity: FileIdentity?
    ) throws
    func removeExtendedAttribute(
        at path: String,
        name: String,
        expectedIdentity: FileIdentity?
    ) throws
}

public protocol TrashEngineProtocol: Sendable {
    var trashRootPath: String { get }

    func moveToTrash(
        paths: [String],
        expectedIdentities: [FileIdentity?]?,
        transactionContext: FileTransactionContext?
    ) async throws -> TrashMoveResult

    func listRecentlyDeleted() async throws -> TrashScanReport

    func restore(
        _ item: TrashItem,
        conflictPolicy: FileConflictPolicy,
        transactionContext: FileTransactionContext?
    ) async throws -> TrashRestoreResult

    func deletePermanently(unitPath: String) async throws
    func emptyTrash() async throws -> Int
}
