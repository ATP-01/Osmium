import Foundation

public enum AssetKind: String, Codable, Sendable, Hashable, CaseIterable {
    case validationFile
    case file
    case walletCard
    case preferenceDomain
    case mobileGestalt
    case container
}

public struct Asset: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let deviceID: String
    public let hostID: String
    public let instanceID: String
    public let kind: AssetKind
    public let logicalKey: String
    public let generation: Int

    public init(
        id: String,
        deviceID: String = "local-device",
        hostID: String = "osmium-app",
        instanceID: String = "default",
        kind: AssetKind,
        logicalKey: String,
        generation: Int = 1
    ) {
        self.id = id
        self.deviceID = deviceID
        self.hostID = hostID
        self.instanceID = instanceID
        self.kind = kind
        self.logicalKey = logicalKey
        self.generation = generation
    }

    public static func validationFile(relativePath: String) -> Asset {
        Asset(
            id: "write-validation:\(relativePath)",
            kind: .validationFile,
            logicalKey: relativePath
        )
    }

    public static func documentFile(relativePath: String) -> Asset {
        Asset(
            id: "documents:\(relativePath)",
            kind: .file,
            logicalKey: relativePath
        )
    }
}

public struct AssetLocation: Codable, Sendable, Hashable {
    public let assetID: String
    public let relativePath: String
    public let fileID: String?
    public let observedAt: Date

    public init(
        assetID: String,
        relativePath: String,
        fileID: String? = nil,
        observedAt: Date = Date()
    ) {
        self.assetID = assetID
        self.relativePath = relativePath
        self.fileID = fileID
        self.observedAt = observedAt
    }
}
