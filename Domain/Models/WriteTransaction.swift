import Foundation

public enum TransactionPhase: String, Codable, Sendable, Hashable, CaseIterable {
    case prepared
    case writing
    case verifying
    case rollingBack
    case completed
    case failed

    public var isIncomplete: Bool {
        switch self {
        case .prepared, .writing, .verifying, .rollingBack:
            return true
        case .completed, .failed:
            return false
        }
    }
}

public enum RecoveryDiagnosis: String, Codable, Sendable, Hashable {
    case untouched
    case alreadyCommitted
    case externalModification
    /// Journal belongs to a privileged/module target the generic local
    /// recovery cannot read or write; surfaced for manual resolution.
    case nonLocalScope
}

public enum ManualRecoveryChoice: String, Codable, Sendable, Hashable {
    case keepExternal
    case forceRestoreBackup
}

public struct FileSnapshot: Codable, Sendable, Hashable {
    public let existed: Bool
    public let sha256: String?
    public let bytes: Int64

    public init(existed: Bool, sha256: String?, bytes: Int64) {
        self.existed = existed
        self.sha256 = sha256
        self.bytes = bytes
    }

    public static let absent = FileSnapshot(existed: false, sha256: nil, bytes: 0)
}

public struct WriteTransactionJournal: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let taskID: UUID
    public let assetID: String
    public let relativePath: String
    public var phase: TransactionPhase
    public let beforeExisted: Bool
    public let beforeHash: String?
    public let beforeBytes: Int64
    public let afterExisted: Bool
    public let afterHash: String?
    public let afterBytes: Int64
    public let backupVersionID: UUID
    public let backupBlobDigest: String?
    public let targetBlobDigest: String?
    public var stagedRelativePath: String?
    public var needsManualResolution: Bool
    public var recoveryDiagnosis: RecoveryDiagnosis?
    public var observedExistedAtRecovery: Bool?
    public var observedHashAtRecovery: String?
    public var errorMessage: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        taskID: UUID,
        assetID: String,
        relativePath: String,
        phase: TransactionPhase,
        beforeExisted: Bool,
        beforeHash: String?,
        beforeBytes: Int64,
        afterExisted: Bool,
        afterHash: String?,
        afterBytes: Int64,
        backupVersionID: UUID,
        backupBlobDigest: String?,
        targetBlobDigest: String?,
        stagedRelativePath: String? = nil,
        needsManualResolution: Bool = false,
        recoveryDiagnosis: RecoveryDiagnosis? = nil,
        observedExistedAtRecovery: Bool? = nil,
        observedHashAtRecovery: String? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.assetID = assetID
        self.relativePath = relativePath
        self.phase = phase
        self.beforeExisted = beforeExisted
        self.beforeHash = beforeHash
        self.beforeBytes = beforeBytes
        self.afterExisted = afterExisted
        self.afterHash = afterHash
        self.afterBytes = afterBytes
        self.backupVersionID = backupVersionID
        self.backupBlobDigest = backupBlobDigest
        self.targetBlobDigest = targetBlobDigest
        self.stagedRelativePath = stagedRelativePath
        self.needsManualResolution = needsManualResolution
        self.recoveryDiagnosis = recoveryDiagnosis
        self.observedExistedAtRecovery = observedExistedAtRecovery
        self.observedHashAtRecovery = observedHashAtRecovery
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func matchesBefore(_ snapshot: FileSnapshot) -> Bool {
        snapshot.existed == beforeExisted && snapshot.sha256 == beforeHash
    }

    public func matchesAfter(_ snapshot: FileSnapshot) -> Bool {
        snapshot.existed == afterExisted && snapshot.sha256 == afterHash
    }
}

public struct WritePlan: Sendable, Hashable {
    public let idempotencyKey: String
    public let asset: Asset
    public let relativePath: String
    public let expectedBaseExisted: Bool
    public let expectedBaseHash: String?
    public let newContent: Data
    public let note: String?

    public init(
        idempotencyKey: String = UUID().uuidString,
        asset: Asset,
        relativePath: String,
        expectedBaseExisted: Bool,
        expectedBaseHash: String?,
        newContent: Data,
        note: String? = nil
    ) {
        self.idempotencyKey = idempotencyKey
        self.asset = asset
        self.relativePath = relativePath
        self.expectedBaseExisted = expectedBaseExisted
        self.expectedBaseHash = expectedBaseHash
        self.newContent = newContent
        self.note = note
    }
}

public struct RestorePlan: Sendable, Hashable {
    public let idempotencyKey: String
    public let asset: Asset
    public let relativePath: String
    public let targetVersionID: UUID
    public let expectedBaseExisted: Bool
    public let expectedBaseHash: String?

    public init(
        idempotencyKey: String = UUID().uuidString,
        asset: Asset,
        relativePath: String,
        targetVersionID: UUID,
        expectedBaseExisted: Bool,
        expectedBaseHash: String?
    ) {
        self.idempotencyKey = idempotencyKey
        self.asset = asset
        self.relativePath = relativePath
        self.targetVersionID = targetVersionID
        self.expectedBaseExisted = expectedBaseExisted
        self.expectedBaseHash = expectedBaseHash
    }
}

public struct WriteReceipt: Sendable, Hashable {
    public let taskID: UUID
    public let transactionID: UUID
    public let backupVersionID: UUID
    public let committedVersionID: UUID
    public let verifiedExisted: Bool
    public let verifiedHash: String?
    public let verifiedBytes: Int64

    public init(
        taskID: UUID,
        transactionID: UUID,
        backupVersionID: UUID,
        committedVersionID: UUID,
        verifiedExisted: Bool,
        verifiedHash: String?,
        verifiedBytes: Int64
    ) {
        self.taskID = taskID
        self.transactionID = transactionID
        self.backupVersionID = backupVersionID
        self.committedVersionID = committedVersionID
        self.verifiedExisted = verifiedExisted
        self.verifiedHash = verifiedHash
        self.verifiedBytes = verifiedBytes
    }
}

public struct RecoveryScanReport: Sendable, Hashable {
    public let scannedCount: Int
    public let autoCompletedIDs: [UUID]
    public let autoRolledBackIDs: [UUID]
    public let blockedForManualResolution: [WriteTransactionJournal]

    public init(
        scannedCount: Int,
        autoCompletedIDs: [UUID],
        autoRolledBackIDs: [UUID],
        blockedForManualResolution: [WriteTransactionJournal]
    ) {
        self.scannedCount = scannedCount
        self.autoCompletedIDs = autoCompletedIDs
        self.autoRolledBackIDs = autoRolledBackIDs
        self.blockedForManualResolution = blockedForManualResolution
    }

    public static let empty = RecoveryScanReport(
        scannedCount: 0,
        autoCompletedIDs: [],
        autoRolledBackIDs: [],
        blockedForManualResolution: []
    )
}
