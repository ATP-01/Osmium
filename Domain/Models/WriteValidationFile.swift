import Foundation

public struct WriteValidationFile: Codable, Sendable, Hashable, Identifiable {
    public var id: String { relativePath }
    public let name: String
    public let relativePath: String
    public let assetID: String
    public let bytes: Int64
    public let modifiedAt: Date
    public let sha256: String
    public let versionCount: Int
    public let isBlockedForRecovery: Bool

    public init(
        name: String,
        relativePath: String,
        assetID: String,
        bytes: Int64,
        modifiedAt: Date,
        sha256: String,
        versionCount: Int,
        isBlockedForRecovery: Bool
    ) {
        self.name = name
        self.relativePath = relativePath
        self.assetID = assetID
        self.bytes = bytes
        self.modifiedAt = modifiedAt
        self.sha256 = sha256
        self.versionCount = versionCount
        self.isBlockedForRecovery = isBlockedForRecovery
    }
}

public enum DiffLineKind: String, Sendable, Hashable {
    case unchanged
    case removed
    case added
}

public struct DiffLine: Sendable, Hashable, Identifiable {
    public let id: Int
    public let kind: DiffLineKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let text: String

    public init(
        id: Int,
        kind: DiffLineKind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        text: String
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
    }
}

public struct TextDiff: Sendable, Hashable {
    public let lines: [DiffLine]
    public let addedCount: Int
    public let removedCount: Int
    public let beforeHash: String?
    public let afterHash: String
    public let beforeBytes: Int64
    public let afterBytes: Int64
    public let isNewFile: Bool

    public init(
        lines: [DiffLine],
        addedCount: Int,
        removedCount: Int,
        beforeHash: String?,
        afterHash: String,
        beforeBytes: Int64,
        afterBytes: Int64,
        isNewFile: Bool
    ) {
        self.lines = lines
        self.addedCount = addedCount
        self.removedCount = removedCount
        self.beforeHash = beforeHash
        self.afterHash = afterHash
        self.beforeBytes = beforeBytes
        self.afterBytes = afterBytes
        self.isNewFile = isNewFile
    }

    public var hasChanges: Bool {
        isNewFile || beforeHash != afterHash
    }
}
