import Foundation

public enum FileSearchMode: Sendable, Hashable {
    case nameContains(String)
    case largestFiles(topCount: Int)
}

public struct FileSearchOptions: Sendable, Hashable {
    public static let defaultResultLimit = 1000
    public static let defaultLargestCount = 100

    public let mode: FileSearchMode
    public let resultLimit: Int
    public let followSymlinks: Bool
    public let includeHidden: Bool
    public let progressThrottleInterval: TimeInterval

    public init(
        mode: FileSearchMode,
        resultLimit: Int = FileSearchOptions.defaultResultLimit,
        followSymlinks: Bool = false,
        includeHidden: Bool = true,
        progressThrottleInterval: TimeInterval = 0.25
    ) {
        self.mode = mode
        self.resultLimit = resultLimit
        self.followSymlinks = followSymlinks
        self.includeHidden = includeHidden
        self.progressThrottleInterval = progressThrottleInterval
    }
}

public struct FileSearchMatch: Codable, Sendable, Hashable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let isRegularFile: Bool
    public let fileSize: UInt64
    public let diskSize: UInt64
    public let modifiedAt: Date
    public let createdAt: Date
    public let identity: FileIdentity

    public init(
        path: String,
        name: String,
        isDirectory: Bool,
        isRegularFile: Bool,
        fileSize: UInt64,
        diskSize: UInt64,
        modifiedAt: Date,
        createdAt: Date,
        identity: FileIdentity
    ) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.isRegularFile = isRegularFile
        self.fileSize = fileSize
        self.diskSize = diskSize
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
        self.identity = identity
    }
}

public struct FileSearchProgress: Sendable, Hashable {
    public let visitedCount: Int
    public let matchedCount: Int
    public let currentDirectory: String

    public init(visitedCount: Int, matchedCount: Int, currentDirectory: String) {
        self.visitedCount = visitedCount
        self.matchedCount = matchedCount
        self.currentDirectory = currentDirectory
    }
}

public struct FileSearchResult: Sendable, Hashable {
    public let matches: [FileSearchMatch]
    public let visitedCount: Int
    public let wasCancelled: Bool
    public let reachedLimit: Bool
    public let hadUnreadableItems: Bool

    public init(
        matches: [FileSearchMatch],
        visitedCount: Int,
        wasCancelled: Bool,
        reachedLimit: Bool,
        hadUnreadableItems: Bool
    ) {
        self.matches = matches
        self.visitedCount = visitedCount
        self.wasCancelled = wasCancelled
        self.reachedLimit = reachedLimit
        self.hadUnreadableItems = hadUnreadableItems
    }
}

public struct ScanTaskSnapshot: Codable, Sendable, Hashable {
    public static let currentUnitsVersion = 2

    public let name: String
    public var identifier: String
    public var generation: UInt64
    public var running: Bool
    public var paused: Bool
    public var interrupted: Bool
    public var userPaused: Bool
    public var status: String
    public var fraction: Double
    public var finishedAt: Date?
    public var lastResult: [String: String]?
    public var unitsVersion: Int

    public init(
        name: String,
        identifier: String = UUID().uuidString,
        generation: UInt64 = 0,
        running: Bool = false,
        paused: Bool = false,
        interrupted: Bool = false,
        userPaused: Bool = false,
        status: String = "",
        fraction: Double = -1,
        finishedAt: Date? = nil,
        lastResult: [String: String]? = nil,
        unitsVersion: Int = ScanTaskSnapshot.currentUnitsVersion
    ) {
        self.name = name
        self.identifier = identifier
        self.generation = generation
        self.running = running
        self.paused = paused
        self.interrupted = interrupted
        self.userPaused = userPaused
        self.status = status
        self.fraction = fraction
        self.finishedAt = finishedAt
        self.lastResult = lastResult
        self.unitsVersion = unitsVersion
    }
}

public struct FileFavorite: Codable, Sendable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    public let title: String
    public var customName: String?
    public let readOnly: Bool

    public var displayTitle: String {
        if let customName, !customName.isEmpty {
            return customName
        }
        if !title.isEmpty {
            return title
        }
        let leaf = (path as NSString).lastPathComponent
        return leaf.isEmpty ? path : leaf
    }

    public init(
        path: String,
        title: String,
        customName: String? = nil,
        readOnly: Bool = false
    ) {
        self.path = path
        self.title = title
        self.customName = customName
        self.readOnly = readOnly
    }
}

public protocol FileSearchEngineProtocol: Sendable {
    func search(
        rootPath: String,
        options: FileSearchOptions,
        onProgress: (@Sendable (FileSearchProgress) -> Void)?
    ) async throws -> FileSearchResult
}

public protocol FavoriteStoreProtocol: Sendable {
    func allFavorites() async throws -> [FileFavorite]
    func isFavorite(path: String) async throws -> Bool
    func setFavorite(path: String, title: String?, readOnly: Bool, isFavorite: Bool) async throws -> [FileFavorite]
    func renameFavorite(path: String, customName: String?) async throws -> [FileFavorite]
    func moveFavorite(from sourceIndex: Int, to destinationIndex: Int) async throws -> Bool
}
