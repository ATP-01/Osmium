import Foundation

public struct BlobRecord: Codable, Sendable, Hashable, Identifiable {
    public var id: String { digest }
    public let digest: String
    public let bytes: Int64
    public var refs: Int
    public let createdAt: Date

    public init(
        digest: String,
        bytes: Int64,
        refs: Int = 1,
        createdAt: Date = Date()
    ) {
        self.digest = digest
        self.bytes = bytes
        self.refs = refs
        self.createdAt = createdAt
    }
}

public enum VersionDirection: String, Codable, Sendable, Hashable {
    case preWriteBackup
    case postWriteCommit
    case preRestoreBackup
    case restoreCommit
    case recoveryCommit
    case manualResolution
}

public struct VersionEntry: Codable, Sendable, Hashable {
    public let relativePath: String
    public let existed: Bool
    public let blobDigest: String?
    public let bytes: Int64

    public init(
        relativePath: String,
        existed: Bool,
        blobDigest: String?,
        bytes: Int64
    ) {
        self.relativePath = relativePath
        self.existed = existed
        self.blobDigest = blobDigest
        self.bytes = bytes
    }
}

public struct VersionManifest: Codable, Sendable, Hashable {
    public let schemaVersion: Int
    public let versionID: UUID
    public let assetID: String
    public let parentVersionID: UUID?
    public let direction: VersionDirection
    public let taskID: UUID
    public let createdAt: Date
    public let note: String?
    public let entries: [VersionEntry]

    public init(
        schemaVersion: Int = 1,
        versionID: UUID,
        assetID: String,
        parentVersionID: UUID? = nil,
        direction: VersionDirection,
        taskID: UUID,
        createdAt: Date = Date(),
        note: String? = nil,
        entries: [VersionEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.versionID = versionID
        self.assetID = assetID
        self.parentVersionID = parentVersionID
        self.direction = direction
        self.taskID = taskID
        self.createdAt = createdAt
        self.note = note
        self.entries = entries
    }
}

public struct VersionRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let assetID: String
    public let relativePath: String
    public let parentVersionID: UUID?
    public let manifestHash: String
    public let direction: VersionDirection
    public let existed: Bool
    public let contentDigest: String?
    public let bytes: Int64
    public var pinned: Bool
    public let createdAt: Date
    public let taskID: UUID
    public let note: String?

    public init(
        id: UUID = UUID(),
        assetID: String,
        relativePath: String,
        parentVersionID: UUID? = nil,
        manifestHash: String,
        direction: VersionDirection,
        existed: Bool,
        contentDigest: String?,
        bytes: Int64,
        pinned: Bool = false,
        createdAt: Date = Date(),
        taskID: UUID,
        note: String? = nil
    ) {
        self.id = id
        self.assetID = assetID
        self.relativePath = relativePath
        self.parentVersionID = parentVersionID
        self.manifestHash = manifestHash
        self.direction = direction
        self.existed = existed
        self.contentDigest = contentDigest
        self.bytes = bytes
        self.pinned = pinned
        self.createdAt = createdAt
        self.taskID = taskID
        self.note = note
    }
}
