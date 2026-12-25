import Foundation

public enum ArchiveFormat: String, Codable, Sendable, Hashable, CaseIterable {
    case zip
    case tar
    case tarGz
    case gzip
}

public struct ArchiveLimits: Sendable, Hashable {
    public static let defaultMaxEntries = 100_000
    public static let defaultMaxPathDepth = 128
    public static let defaultMaxPathBytes = 1024
    public static let defaultMaxUncompressedBytes: UInt64 = 2 * 1024 * 1024 * 1024
    public static let defaultMaxWriteNestingDepth = 64
    public static let defaultZip64Threshold: UInt64 = 0xFFFF_FFFF

    public let maxEntries: Int
    public let maxPathDepth: Int
    public let maxPathBytes: Int
    public let maxUncompressedBytes: UInt64
    public let maxWriteNestingDepth: Int
    public let zip64Threshold: UInt64

    public init(
        maxEntries: Int = ArchiveLimits.defaultMaxEntries,
        maxPathDepth: Int = ArchiveLimits.defaultMaxPathDepth,
        maxPathBytes: Int = ArchiveLimits.defaultMaxPathBytes,
        maxUncompressedBytes: UInt64 = ArchiveLimits.defaultMaxUncompressedBytes,
        maxWriteNestingDepth: Int = ArchiveLimits.defaultMaxWriteNestingDepth,
        zip64Threshold: UInt64 = ArchiveLimits.defaultZip64Threshold
    ) {
        self.maxEntries = maxEntries
        self.maxPathDepth = maxPathDepth
        self.maxPathBytes = maxPathBytes
        self.maxUncompressedBytes = maxUncompressedBytes
        self.maxWriteNestingDepth = maxWriteNestingDepth
        self.zip64Threshold = zip64Threshold
    }

    public static let standard = ArchiveLimits()
}

public struct ArchiveEntryInfo: Codable, Sendable, Hashable {
    public let name: String
    public let safeRelativePath: String?
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let uncompressedSize: UInt64
    public let compressedSize: UInt64
    public let crc32: UInt32
    public let compressionMethod: UInt16
    public let posixMode: UInt16?
    public let modifiedAt: Date?
    public let isEncrypted: Bool

    public init(
        name: String,
        safeRelativePath: String?,
        isDirectory: Bool,
        isSymlink: Bool,
        uncompressedSize: UInt64,
        compressedSize: UInt64,
        crc32: UInt32,
        compressionMethod: UInt16,
        posixMode: UInt16?,
        modifiedAt: Date?,
        isEncrypted: Bool
    ) {
        self.name = name
        self.safeRelativePath = safeRelativePath
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.uncompressedSize = uncompressedSize
        self.compressedSize = compressedSize
        self.crc32 = crc32
        self.compressionMethod = compressionMethod
        self.posixMode = posixMode
        self.modifiedAt = modifiedAt
        self.isEncrypted = isEncrypted
    }
}

public struct ArchiveWriteOptions: Sendable, Hashable {
    public static let containerMetadataName = ".com.apple.mobile_container_manager.metadata.plist"
    public static let containerMetadataStandIn = ".wq-container-metadata.plist"

    public let format: ArchiveFormat
    public let skipUnreadable: Bool
    public let expectedUnreadableNames: Set<String>
    public let limits: ArchiveLimits

    public init(
        format: ArchiveFormat = .zip,
        skipUnreadable: Bool = false,
        expectedUnreadableNames: Set<String> = [ArchiveWriteOptions.containerMetadataName],
        limits: ArchiveLimits = .standard
    ) {
        self.format = format
        self.skipUnreadable = skipUnreadable
        self.expectedUnreadableNames = expectedUnreadableNames
        self.limits = limits
    }
}

public struct ArchiveWriteReport: Sendable, Hashable {
    public let archivePath: String
    public let entryCount: Int
    public let bytesRead: UInt64
    public let skippedCount: Int
    public let unreadableCount: Int
    public let expectedUnreadableCount: Int

    public init(
        archivePath: String,
        entryCount: Int,
        bytesRead: UInt64,
        skippedCount: Int,
        unreadableCount: Int,
        expectedUnreadableCount: Int
    ) {
        self.archivePath = archivePath
        self.entryCount = entryCount
        self.bytesRead = bytesRead
        self.skippedCount = skippedCount
        self.unreadableCount = unreadableCount
        self.expectedUnreadableCount = expectedUnreadableCount
    }
}

public struct ArchiveExtractOptions: Sendable, Hashable {
    public let limits: ArchiveLimits
    public let ignoreMacOSMetadata: Bool
    public let remapContainerMetadata: Bool
    public let overwriteExisting: Bool

    public init(
        limits: ArchiveLimits = .standard,
        ignoreMacOSMetadata: Bool = true,
        remapContainerMetadata: Bool = true,
        overwriteExisting: Bool = false
    ) {
        self.limits = limits
        self.ignoreMacOSMetadata = ignoreMacOSMetadata
        self.remapContainerMetadata = remapContainerMetadata
        self.overwriteExisting = overwriteExisting
    }
}

public struct ArchiveExtractReport: Sendable, Hashable {
    public let extractedFiles: Int
    public let skippedEntries: Int
    public let bytesWritten: UInt64
    public let extractedPaths: [String]
    public let backupVersionIDs: [UUID]

    public init(
        extractedFiles: Int,
        skippedEntries: Int,
        bytesWritten: UInt64,
        extractedPaths: [String],
        backupVersionIDs: [UUID] = []
    ) {
        self.extractedFiles = extractedFiles
        self.skippedEntries = skippedEntries
        self.bytesWritten = bytesWritten
        self.extractedPaths = extractedPaths
        self.backupVersionIDs = backupVersionIDs
    }
}

public protocol ArchiveIOProtocol: Sendable {
    func sanitizeEntryPath(_ rawName: String) -> String?

    func writeZip(
        sourcePaths: [String],
        to zipPath: String,
        options: ArchiveWriteOptions,
        progress: (@Sendable (UInt64) -> Void)?
    ) async throws -> ArchiveWriteReport

    func extractArchive(
        at archivePath: String,
        to destinationDirectory: String,
        options: ArchiveExtractOptions,
        transactionContext: FileTransactionContext?,
        progress: (@Sendable (UInt64) -> Void)?
    ) async throws -> ArchiveExtractReport

    func extractArchiveMapped(
        at archivePath: String,
        allowedRootDirectory: String,
        options: ArchiveExtractOptions,
        transactionContext: FileTransactionContext?,
        progress: (@Sendable (UInt64) -> Void)?,
        mapper: @Sendable (String) -> String?
    ) async throws -> ArchiveExtractReport

    func listEntries(at archivePath: String) throws -> [ArchiveEntryInfo]

    func readMember(
        at archivePath: String,
        memberName: String,
        maxSize: Int
    ) throws -> Data?
}
